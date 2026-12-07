#include "../../includes/channels.h"
#include "../../includes/packet.h"
#include "../../includes/protocol.h"
#include "../../includes/socket.h"
#include "../../includes/connection.h"

module TCPP {
    provides interface TCP;
    uses interface Tinynet;
    

    uses interface Hashmap<conn_store> as Ports;
    uses interface Timer<TMilli> as Timeout;
}

implementation {

    conn_store1 connections[MAX_CONNECTIONS];
    uint16_t TinynetPacketSeq = 0;
    void makePack(pack *Package, uint16_t src, uint16_t dest, uint16_t TTL, uint16_t origin, uint16_t protocol, uint16_t seq, uint8_t* payload, uint8_t length);
    void makeSegment(transport* Segment, uint8_t src_port, uint8_t dest_port, uint8_t seq, uint8_t ack, uint8_t flag, uint8_t* payload, uint8_t length);
    uint8_t mySeq = 0;


   


    bool activePort(uint8_t port){
        return FALSE;
    }

    event void Tinynet.transportPacketRecieve(pack* myMsg, uint16_t src){
        transport* mySeg = (transport*) myMsg->payload;

        dbg(TRANSPORT_CHANNEL, "TCP Packet Arrived\n");
        dbg(TRANSPORT_CHANNEL, "Flag: %d\n", mySeg->flag);
    }

    command error_t TCP.stateChange(uint8_t flag, uint8_t port){
        return FAIL;
    }

    command error_t TCP.sendSetup(uint8_t* payload, uint8_t dest, uint8_t src_port, uint8_t dest_port){
        pack sendPack;
        transport sendSegment;
        uint8_t* ptr_payload;
        
        makeSegment(&sendSegment, src_port, dest_port, mySeq, 0, ACT_SYN, payload, SEGMENT_MAX_PAYLOAD_SIZE);
        ptr_payload = (uint8_t*) &sendSegment;

        makePack(&sendPack, TOS_NODE_ID, dest, MAX_TTL, PROTOCOL_TCP, PROTOCOL_IP, 0, ptr_payload, PACKET_MAX_PAYLOAD_SIZE);
        return call Tinynet.send(&sendPack, dest);
    }

    command error_t TCP.sendData(uint8_t* payload, uint8_t len, uint8_t dest, uint8_t port){
        return FAIL;
    }

    command error_t TCP.processData(uint8_t* payload, uint8_t port){
        return FAIL;
    }

    

    //BUFFER HELPERS
    void copyFromBuffer(uint8_t* buff, uint8_t startIndx, uint8_t* out, uint8_t length) {
        uint8_t i;
        for (i = 0; i < length; i++) {
            out[i] = buff[(startIndx + i) % SOCKET_BUFFER_SIZE];
        }
    }

    void writeToBuffer(uint8_t* buff, uint8_t startIndx, uint8_t* in, uint8_t length) {
        uint8_t i;
        for (i = 0; i < length; i++) {
            buff[(startIndx + i) % SOCKET_BUFFER_SIZE] = in[i];
        }
    }

    uint16_t min3(uint16_t a, uint16_t b, uint16_t c) {
        uint16_t minVal = (a < b) ? a : b;
        return (minVal < c) ? minVal : c;
    }

    //CONNECTION TABLE HELPERS
    conn_store1* findConnection(uint8_t localPort, uint16_t remoteAddr, uint8_t remotePort) {
        uint8_t i;
        for (i = 0; i < MAX_CONNECTIONS; i++) {
            if (connections[i].isActive &&
                connections[i].state != LISTENING &&
                connections[i].src_port == localPort &&
                connections[i].dest_addr == remoteAddr &&
                connections[i].dest_port == remotePort) {
                return &connections[i];
            }
        }
        return NULL;
    }

    conn_store1* findListener(uint8_t localPort) {
        uint8_t i;
        for (i = 0; i < MAX_CONNECTIONS; i++) {
            if (connections[i].isActive &&
                connections[i].state == LISTENING &&
                connections[i].src_port == localPort) {
                return &connections[i];
            }
        }
        return NULL;
    }

    conn_store1* allocateConnection() {
        uint8_t i;
        for (i = 0; i < MAX_CONNECTIONS; i++) {
            if (!connections[i].isActive) {
                memset(&connections[i], 0, sizeof(conn_store1));
                connections[i].isActive = TRUE;
                connections[i].senderWindowLim = DEFAULT_SENDER_WND;
                connections[i].advWindowLim = SOCKET_BUFFER_SIZE;
                return &connections[i];
            }
        }
        return NULL;
    }

    //WRAP TCP HEADER AND PAYLOAD IN TINYNET PACK
    error_t sendTransportPacket(conn_store1* connection, uint8_t flags, uint16_t seq,
                                uint16_t ack, uint8_t window, uint8_t* data, uint8_t dataLength) {
        pack ipPkt;
        uint8_t rawBuf[PACKET_MAX_PAYLOAD_SIZE];
        tcp_hdr* hdr = (tcp_hdr*) rawBuf;
        error_t res;

        memset(&ipPkt, 0, sizeof(pack));
        memset(rawBuf, 0, PACKET_MAX_PAYLOAD_SIZE);

        hdr->srcPort = connection->src_port;
        hdr->destPort = connection->dest_port;
        hdr->flags = flags;
        hdr->seqNum = seq;
        hdr->AckSeqNum = ack;
        hdr->advertisedWindow = window;
        hdr->length = dataLength;

        if (dataLength > 0 && data != NULL) {
            memcpy(rawBuf + sizeof(tcp_hdr), data, dataLength);
        }

        ipPkt.origin = TOS_NODE_ID;
        ipPkt.src = TOS_NODE_ID;
        ipPkt.dest = connection->dest_addr;
        ipPkt.TTL = MAX_TTL;
        ipPkt.protocol = PROTOCOL_TCP;
        ipPkt.seq = ++TinynetPacketSeq;
        memcpy(ipPkt.payload, rawBuf, sizeof(tcp_hdr) + dataLength);

        res = call Tinynet.send(&ipPkt, connection->dest_addr);

        dbg(TRANSPORT_CHANNEL,
            "TX node=%u dest=%u ports=%u:%u flag=%u seq=%u ack=%u res=%u\n",
            TOS_NODE_ID, ipPkt.dest, hdr->srcPort, hdr->destPort,
            hdr->flags, hdr->seqNum, hdr->AckSeqNum, res);

        return res;
    }

    //SLIDING WINDOW SENDER
    void testSendData(conn_store1* connection) {
        uint16_t inFlightBytes;
        uint16_t effectiveWindow;
        uint16_t usableWindow;
        uint16_t unSentBytes;
        uint8_t maxData;
        uint8_t sendLength;
        uint8_t startIndx;
        uint8_t currentWindow;
        uint8_t payload[PACKET_MAX_PAYLOAD_SIZE];

        if (connection->connInProg || connection->state != ESTABLISHED) {
            return;
        }

        inFlightBytes = connection->nxtUnSentByte - connection->oldestUnAckedByte;
        effectiveWindow = min3(connection->senderWindowLim, connection->advWindowLim, SOCKET_BUFFER_SIZE);
        maxData = PACKET_MAX_PAYLOAD_SIZE - sizeof(tcp_hdr);

        if (inFlightBytes >= effectiveWindow) {
            return;
        }

        usableWindow = effectiveWindow - inFlightBytes;
        unSentBytes = connection->queuedAppBytes - inFlightBytes;

        if (unSentBytes == 0) {
            return;
        }

        sendLength = (uint8_t) min3(maxData, usableWindow, unSentBytes);
        startIndx = (connection->lastAck + inFlightBytes) % SOCKET_BUFFER_SIZE;
        copyFromBuffer(connection->sendBuff, startIndx, payload, sendLength);
        currentWindow = SOCKET_BUFFER_SIZE - connection->unreadBytes;

        if (sendTransportPacket(connection, DATA_FLAG, connection->nxtUnSentByte, connection->nxtExpectedByte, currentWindow, payload, sendLength) == SUCCESS) {

            

            if (inFlightBytes == 0) {
                connection->lastConnectionTime = call Timeout.getNow();
            }
            connection->nxtUnSentByte += sendLength;
            connection->retUnAckedBytes += sendLength;

            dbg(TRANSPORT_CHANNEL, "TX_DATA node=%u seq=%u len=%u inFlight=%u peerWnd=%u\n",
                TOS_NODE_ID, connection->nxtUnSentByte - sendLength, sendLength,
                connection->nxtUnSentByte - connection->oldestUnAckedByte, connection->advWindowLim);
        }
    }

    task void serviceConnectionsTask() {
        uint8_t i;
        for (i = 0; i < MAX_CONNECTIONS; i++) {
            if (connections[i].isActive && connections[i].state == ESTABLISHED) {
                testSendData(&connections[i]);
            }
        }
    }

    //ACK AND DATA HANDLERS
    void handleAckSegment(tcp_hdr* seg, conn_store1* connection, uint8_t peerAdvertisedWindow) {
        uint16_t newlyAcked;

        connection->advWindowLim = peerAdvertisedWindow;
        if (seg->AckSeqNum > connection->oldestUnAckedByte && seg->AckSeqNum <= connection->nxtUnSentByte) {
            newlyAcked = seg->AckSeqNum - connection->oldestUnAckedByte;

            connection->lastAck = (connection->lastAck + newlyAcked) % SOCKET_BUFFER_SIZE;
            connection->queuedAppBytes -= newlyAcked;
            connection->retUnAckedBytes -= newlyAcked;
            connection->oldestUnAckedByte = seg->AckSeqNum;
            connection->bytesAcked += newlyAcked;
            connection->retransmitCount = 0;

            if (connection->oldestUnAckedByte < connection->nxtUnSentByte) {
                connection->lastConnectionTime = call Timeout.getNow();
            }
        }
        post serviceConnectionsTask();
    }

    void handleData(conn_store1* connection, uint16_t seqNum, uint8_t* data, uint8_t length) {
        uint8_t freeSpace = SOCKET_BUFFER_SIZE - connection->unreadBytes;
        uint8_t currentWindow;

        if(length == 0){
            dbg(TRANSPORT_CHANNEL, "node=%u RX_WND_PROBE advWnd=%u\n", TOS_NODE_ID, freeSpace);
        }else if(seqNum == connection->nxtExpectedByte && length <= freeSpace) {
            writeToBuffer(connection->rcvdBuff, connection->lastRcvdByte, data, length);
            connection->lastRcvdByte = (connection->lastRcvdByte + length) % SOCKET_BUFFER_SIZE;
            connection->unreadBytes += length;
            connection->nxtExpectedByte += length;
        } else {
            dbg(TRANSPORT_CHANNEL, "Discarding packet due to OOR, duplicate or buffer full\n");
        }

        currentWindow = SOCKET_BUFFER_SIZE - connection->unreadBytes;
        sendTransportPacket(connection, ACK_FLAG, connection->nxtUnSentByte,
                            connection->nxtExpectedByte, currentWindow, NULL, 0);
    }

    //INCOMING PACKET DISPATCHER
    event void Tinynet.receiveTCP(pack* ipMsg) {
        tcp_hdr* seg = (tcp_hdr*) ipMsg->payload;
        uint8_t* data = ((uint8_t*) ipMsg->payload) + sizeof(tcp_hdr);
        conn_store1* conn = findConnection(seg->destPort, ipMsg->src, seg->srcPort);

        dbg(TRANSPORT_CHANNEL, "receiveTCP Packet Arrived\n");
        dbg(TRANSPORT_CHANNEL, "Flag: %d\n", seg->flags);

        dbg(TRANSPORT_CHANNEL,
            "RX node=%u ipSrc=%u ports=%u->%u flag=%u seq=%u ack=%u connFound=%u state=%u\n",
            TOS_NODE_ID, ipMsg->src, seg->srcPort, seg->destPort, seg->flags,
            seg->seqNum, seg->AckSeqNum, (conn != NULL), (conn != NULL ? conn->state : 255));

        if (conn == NULL && seg->flags == SYN_FLAG) {

            dbg(TRANSPORT_CHANNEL,
                "MISS node=%u slot0: active=%u state=%u localP=%u remAddr=%u remP=%u\n",
                TOS_NODE_ID, connections[0].isActive, connections[0].state,
                connections[0].src_port, connections[0].dest_addr, connections[0].dest_port);



            if (findListener(seg->destPort) != NULL) {
                conn = allocateConnection();
                if (conn != NULL) {
                    conn->src_port = seg->destPort;
                    conn->dest_addr = ipMsg->src;
                    conn->dest_port = seg->srcPort;
                    conn->state = SYN_RCVD;
                    conn->oldestUnAckedByte = 1;
                    conn->nxtUnSentByte = 2;
                    conn->nxtExpectedByte = seg->seqNum + 1;
                    conn->advWindowLim = seg->advertisedWindow;
                    conn->lastConnectionTime = call Timeout.getNow();
                    sendTransportPacket(conn, SYN_FLAG | ACK_FLAG, 1, conn->nxtExpectedByte, SOCKET_BUFFER_SIZE, NULL, 0);
                }
            }
            return;
        }

        if (conn == NULL && seg->flags == (SYN_FLAG | ACK_FLAG)) {
            dbg(TRANSPORT_CHANNEL,
                "MISS node=%u slot0: active=%u state=%u localP=%u remAddr=%u remP=%u\n",
                TOS_NODE_ID, connections[0].isActive, connections[0].state,
                connections[0].src_port, connections[0].dest_addr, connections[0].dest_port);
            return;
        }


        if (conn == NULL) return;

        switch (conn->state) {
            case SYN_SENT:
                if (seg->flags == (SYN_FLAG | ACK_FLAG) && seg->AckSeqNum == conn->nxtUnSentByte) {
                    conn->oldestUnAckedByte = seg->AckSeqNum;
                    conn->nxtExpectedByte = seg->seqNum + 1;
                    conn->advWindowLim = seg->advertisedWindow;
                    conn->state = ESTABLISHED;
                    conn->retransmitCount = 0;
                    sendTransportPacket(conn, ACK_FLAG, conn->nxtUnSentByte, conn->nxtExpectedByte, SOCKET_BUFFER_SIZE, NULL, 0);

                    dbg(TRANSPORT_CHANNEL, "node=%u STATE->ESTABLISHED sent final ACK ack=%u\n",
                        TOS_NODE_ID, conn->nxtExpectedByte);

                    post serviceConnectionsTask();
                }
                break;

            case SYN_RCVD:
              if (seg->flags == ACK_FLAG && seg->AckSeqNum == conn->nxtUnSentByte) {
                  conn->oldestUnAckedByte = seg->AckSeqNum;
                  conn->state = ESTABLISHED;
                  conn->retransmitCount = 0;
              } else if (seg->flags == SYN_FLAG) {
                  sendTransportPacket(conn, SYN_FLAG | ACK_FLAG, conn->oldestUnAckedByte,
                                      conn->nxtExpectedByte, SOCKET_BUFFER_SIZE, NULL, 0);
              }
              break;

            case ESTABLISHED:
                if (seg->flags == DATA_FLAG) {
                    handleData(conn, seg->seqNum, data, seg->length);
                } else if (seg->flags == ACK_FLAG) {
                    handleAckSegment(seg, conn, seg->advertisedWindow);
                }else if (seg->flags == FIN_FLAG) {
                    if (seg->seqNum == conn->nxtExpectedByte) {
                        conn->nxtExpectedByte++;
                        conn->state = CLOSE_WAIT;
                        dbg(TRANSPORT_CHANNEL, "node=%u RX_FIN -> CLOSE_WAIT ack=%u\n",
                            TOS_NODE_ID, conn->nxtExpectedByte);
                    }
                    sendTransportPacket(conn, ACK_FLAG, conn->nxtUnSentByte,
                                        conn->nxtExpectedByte,
                                        SOCKET_BUFFER_SIZE - conn->unreadBytes, NULL, 0);
                }else if (seg->flags == (SYN_FLAG | ACK_FLAG)) {
                  sendTransportPacket(conn, ACK_FLAG, conn->nxtUnSentByte,
                                      conn->nxtExpectedByte,
                                      SOCKET_BUFFER_SIZE - conn->unreadBytes, NULL, 0);
              }
                break;


            case FIN_WAIT_A:
                if ((seg->flags & ACK_FLAG) && seg->AckSeqNum == conn->nxtUnSentByte) {
                    conn->oldestUnAckedByte = seg->AckSeqNum;
                    conn->retransmitCount = 0;
                    conn->state = FIN_WAIT_B;
                    dbg(TRANSPORT_CHANNEL, "node=%u FIN_ACKED -> FIN_WAIT_B\n", TOS_NODE_ID);
                }
                if ((seg->flags & FIN_FLAG) && seg->seqNum == conn->nxtExpectedByte) {
                    conn->nxtExpectedByte++;
                    sendTransportPacket(conn, ACK_FLAG, conn->nxtUnSentByte,
                                        conn->nxtExpectedByte,
                                        SOCKET_BUFFER_SIZE - conn->unreadBytes, NULL, 0);
                    if (conn->state == FIN_WAIT_B) {
                        conn->state = TIME_WAIT;
                        conn->timeWaitStart = call Timeout.getNow();
                        dbg(TRANSPORT_CHANNEL, "node=%u RX_FIN -> TIME_WAIT\n", TOS_NODE_ID);
                    } else {
                        conn->state = CLOSING;
                    }
                }
                break;

            case FIN_WAIT_B:
                if (seg->flags & FIN_FLAG) {
                    if (seg->seqNum == conn->nxtExpectedByte) {
                        conn->nxtExpectedByte++;
                    }
                    sendTransportPacket(conn, ACK_FLAG, conn->nxtUnSentByte,
                                        conn->nxtExpectedByte,
                                        SOCKET_BUFFER_SIZE - conn->unreadBytes, NULL, 0);
                    conn->state = TIME_WAIT;
                    conn->timeWaitStart = call Timeout.getNow();
                    dbg(TRANSPORT_CHANNEL, "node=%u RX_FIN -> TIME_WAIT ack=%u\n",
                        TOS_NODE_ID, conn->nxtExpectedByte);
                }
                break;

            case CLOSE_WAIT:
                // Re-ACK duplicate FIN if our first ACK dropped
                if (seg->flags & FIN_FLAG) {
                    sendTransportPacket(conn, ACK_FLAG, conn->nxtUnSentByte,
                                        conn->nxtExpectedByte,
                                        SOCKET_BUFFER_SIZE - conn->unreadBytes, NULL, 0);
                }
                break;

            case LAST_ACK:
                if ((seg->flags & ACK_FLAG) && seg->AckSeqNum == conn->nxtUnSentByte) {
                    conn->oldestUnAckedByte = seg->AckSeqNum;
                    conn->isActive = FALSE;
                    conn->state = CLOSED;
                    dbg(TRANSPORT_CHANNEL, "node=%u LAST_ACK complete -> CLOSED (consumed=%u)\n",
                        TOS_NODE_ID, conn->bytesRead);
                } else if (seg->flags & FIN_FLAG) {
                    // Peer missed our ACK; re-ACK its FIN
                    sendTransportPacket(conn, ACK_FLAG, conn->nxtUnSentByte,
                                        conn->nxtExpectedByte, SOCKET_BUFFER_SIZE, NULL, 0);
                }
                break;

            case TIME_WAIT:
                if (seg->flags & FIN_FLAG) {
                    conn->timeWaitStart = call Timeout.getNow();
                    sendTransportPacket(conn, ACK_FLAG, conn->nxtUnSentByte,
                                        conn->nxtExpectedByte, SOCKET_BUFFER_SIZE, NULL, 0);
                    dbg(TRANSPORT_CHANNEL, "node=%u TIME_WAIT re-ACK duplicate FIN\n", TOS_NODE_ID);
                }
                break;

            
        }
    }


    event void Timeout.fired() {
        static bool printedOnce = FALSE;
        uint32_t timeNow = call Timeout.getNow();
        uint8_t i;

        if (TOS_NODE_ID == 4 && !printedOnce) {
            printedOnce = TRUE;
            dbg(TRANSPORT_CHANNEL, "TIMEOUT_ALIVE node=4 t=%lu\n", timeNow);
        }

        for (i = 0; i < MAX_CONNECTIONS; i++) {
            conn_store1* connection = &connections[i];
            if (!connection->isActive || connection->state == CLOSED || connection->state == LISTENING) {
                continue;
            }

            /*if (TOS_NODE_ID == 4) {
            dbg(TRANSPORT_CHANNEL,
                "TICK node=4 slot=%u state=%u una=%u nxt=%u dt=%lu\n",
                i, connection->state, connection->oldestUnAckedByte,
                connection->nxtUnSentByte, (timeNow - connection->lastConnectionTime));
            }*/

            //Feed test bytes into sendBuff
            if (connection->state == ESTABLISHED && connection->bytesAccepted < connection->targetBytes) {
                uint16_t space = SOCKET_BUFFER_SIZE - connection->queuedAppBytes;
                uint16_t rem = connection->targetBytes - connection->bytesAccepted;
                uint16_t toAdd = min3(space, rem, SOCKET_BUFFER_SIZE);
                uint8_t j;

                for (j = 0; j < toAdd; j++) {
                    connection->sendBuff[connection->lastWritten] = (uint8_t)((connection->bytesAccepted + j) % 256);
                    connection->lastWritten = (connection->lastWritten + 1) % SOCKET_BUFFER_SIZE;
                }
                connection->queuedAppBytes += toAdd;
                connection->bytesAccepted += toAdd;
            }

            // Drain receive buffer
            if (connection->unreadBytes > 0 && !connection->consumerPaused) {
                uint8_t prevWindow = SOCKET_BUFFER_SIZE - connection->unreadBytes;
                uint8_t count = (uint8_t) connection->unreadBytes;
                uint8_t k;

                for (k = 0; k < count; k++) {
                    uint8_t val = connection->rcvdBuff[connection->lastRead];
                    uint8_t expected = (uint8_t)((connection->bytesRead + k) % 256);
                    if (val != expected) {
                        dbg(TRANSPORT_CHANNEL, "MISMATCH at %u: got %u expected %u\n",
                            connection->bytesRead + k, val, expected);
                    }
                    connection->lastRead = (connection->lastRead + 1) % SOCKET_BUFFER_SIZE;
                }
                connection->bytesRead += count;
                connection->unreadBytes = 0;
                dbg(TRANSPORT_CHANNEL, "t=%lu node=%u CONSUMED total=%u\n",
                    timeNow, TOS_NODE_ID, connection->bytesRead);

                // Reopening window update when buffer frees up from zero/low window
                if (prevWindow < (PACKET_MAX_PAYLOAD_SIZE - sizeof(tcp_hdr))) {
                    dbg(TRANSPORT_CHANNEL, "node=%u TX_WND_UPDATE advWnd=%u\n",
                        TOS_NODE_ID, SOCKET_BUFFER_SIZE);
                    sendTransportPacket(connection, ACK_FLAG, connection->nxtUnSentByte,
                                        connection->nxtExpectedByte, SOCKET_BUFFER_SIZE, NULL, 0);
                }
            } 

                // Zero-window probe (runs on sender when unreadBytes == 0)
            if (connection->state == ESTABLISHED &&
                connection->advWindowLim == 0 &&
                connection->queuedAppBytes > 0 &&
                connection->oldestUnAckedByte == connection->nxtUnSentByte) {
                if ((timeNow - connection->lastProbeTime) >= ZERO_WND_PROBE_MS) {
                    connection->lastProbeTime = timeNow;
                    dbg(TRANSPORT_CHANNEL, "node=%u TX_WND_PROBE seq=%u\n",
                        TOS_NODE_ID, connection->nxtUnSentByte);
                    sendTransportPacket(connection, DATA_FLAG, connection->nxtUnSentByte,
                                        connection->nxtExpectedByte,
                                        SOCKET_BUFFER_SIZE - connection->unreadBytes, NULL, 0);
                }
            }

            // Initiate client FIN once all targetBytes are sent & ACKed
            if (connection->state == ESTABLISHED &&
                connection->closeRequested &&
                connection->bytesAccepted >= connection->targetBytes &&
                connection->queuedAppBytes == 0 &&
                connection->oldestUnAckedByte == connection->nxtUnSentByte) {
                connection->state = FIN_WAIT_A;
                connection->retransmitCount = 0;
                connection->lastConnectionTime = timeNow;
                sendTransportPacket(connection, FIN_FLAG, connection->nxtUnSentByte,
                                    connection->nxtExpectedByte,
                                    SOCKET_BUFFER_SIZE - connection->unreadBytes, NULL, 0);
                connection->nxtUnSentByte++;
                dbg(TRANSPORT_CHANNEL, "node=%u TX_FIN -> FIN_WAIT_A\n", TOS_NODE_ID);
            }

            // Server sends FIN from CLOSE_WAIT only after unreadBytes == 0
            if (connection->state == CLOSE_WAIT && connection->unreadBytes == 0) {
                connection->state = LAST_ACK;
                connection->retransmitCount = 0;
                connection->lastConnectionTime = timeNow;
                sendTransportPacket(connection, FIN_FLAG, connection->nxtUnSentByte,
                                    connection->nxtExpectedByte, SOCKET_BUFFER_SIZE, NULL, 0);
                connection->nxtUnSentByte++;
                dbg(TRANSPORT_CHANNEL, "node=%u TX_FIN -> LAST_ACK\n", TOS_NODE_ID);
            }

            //Expire TIME_WAIT only after unreadBytes == 0
            if (connection->state == TIME_WAIT &&
                connection->unreadBytes == 0 &&
                (timeNow - connection->timeWaitStart) >= TIME_WAIT_MS) {
                dbg(TRANSPORT_CHANNEL, "node=%u TIME_WAIT expired -> CLOSED\n", TOS_NODE_ID);
                connection->isActive = FALSE;
                connection->state = CLOSED;
                continue;
            }

        

            //Go-Back-N Timeout Check
            if (connection->oldestUnAckedByte < connection->nxtUnSentByte) {
                if ((timeNow - connection->lastConnectionTime) >= RETRY_TIMEOUT_MS) {
                    if (connection->retransmitCount >= MAX_RETRIES) {
                        dbg(TRANSPORT_CHANNEL, "node=%u Connection failed after max retries\n", TOS_NODE_ID);
                        connection->isActive = FALSE;
                        connection->state = CLOSED;
                    } else {
                        connection->retransmitCount++;
                        connection->lastConnectionTime = timeNow;

                        if (connection->state == SYN_SENT) {
                            dbg(TRANSPORT_CHANNEL, "node=%u RETX SYN retry=%u\n",
                                TOS_NODE_ID, connection->retransmitCount);
                            sendTransportPacket(connection, SYN_FLAG, connection->oldestUnAckedByte,
                                                0, SOCKET_BUFFER_SIZE, NULL, 0);
                        } else if (connection->state == SYN_RCVD) {
                            dbg(TRANSPORT_CHANNEL, "node=%u RETX SYN-ACK retry=%u\n",
                                TOS_NODE_ID, connection->retransmitCount);
                            sendTransportPacket(connection, SYN_FLAG | ACK_FLAG, connection->oldestUnAckedByte,
                                                connection->nxtExpectedByte, SOCKET_BUFFER_SIZE, NULL, 0);
                        } else if (connection->state == ESTABLISHED) {
                            connection->nxtUnSentByte = connection->oldestUnAckedByte;
                            connection->retUnAckedBytes = 0;
                            testSendData(connection);
                        }else if (connection->state == FIN_WAIT_A || connection->state == LAST_ACK) {
                            dbg(TRANSPORT_CHANNEL, "node=%u RETX FIN retry=%u\n",
                                TOS_NODE_ID, connection->retransmitCount);
                            sendTransportPacket(connection, FIN_FLAG, connection->oldestUnAckedByte,
                                                connection->nxtExpectedByte,
                                                SOCKET_BUFFER_SIZE - connection->unreadBytes, NULL, 0);
                        }
                    }
                }
            }

        }
        
        post serviceConnectionsTask();
    }

    



    //TCP INTERFACE COMMANDS
    command void TCP.start() {
        call Timeout.startPeriodic(200);
    }

    command error_t TCP.startServer(uint8_t listenPort) {
        conn_store1* conn = allocateConnection();
        if (conn == NULL) return FAIL;
        conn->src_port = listenPort;
        conn->state = LISTENING;
        dbg(TRANSPORT_CHANNEL, "startServer node=%u port=%u\n", TOS_NODE_ID, listenPort);
        return SUCCESS;
    }

    command error_t TCP.startClient(uint16_t destAddr, uint8_t srcPort, uint8_t destPort, uint16_t transferBytes) {
        conn_store1* conn = allocateConnection();
        if (conn == NULL) return FAIL;
        conn->src_port = srcPort;
        conn->dest_addr = destAddr;
        conn->dest_port = destPort;
        conn->state = SYN_SENT;
        conn->oldestUnAckedByte = 1;
        conn->nxtUnSentByte = 2;
        conn->targetBytes = transferBytes;
        conn->lastConnectionTime = call Timeout.getNow();
        sendTransportPacket(conn, SYN_FLAG, 1, 0, SOCKET_BUFFER_SIZE, NULL, 0);
        dbg(TRANSPORT_CHANNEL, "startClient node=%u port=%u\n", TOS_NODE_ID, srcPort);

        dbg(TRANSPORT_CHANNEL,
            "startClient node=%u slot0: active=%u state=%u localP=%u remAddr=%u remP=%u una=%u nxt=%u\n",
            TOS_NODE_ID, connections[0].isActive, connections[0].state,
            connections[0].src_port, connections[0].dest_addr, connections[0].dest_port,
            connections[0].oldestUnAckedByte, connections[0].nxtUnSentByte);

        conn->closeRequested = TRUE;

        return SUCCESS;
    }


    command error_t TCP.closeClient(uint16_t destAddr, uint8_t srcPort, uint8_t destPort) {
        conn_store1* conn = findConnection(srcPort, destAddr, destPort);
        if (conn == NULL) return FAIL;
        conn->closeRequested = TRUE;
        dbg(TRANSPORT_CHANNEL, "node=%u CLOSE_REQUESTED ports=%u->%u\n",
            TOS_NODE_ID, srcPort, destPort);
        return SUCCESS;
    }

    command error_t TCP.setConsumerPaused(uint8_t localPort, bool paused) {
        uint8_t i;
        bool updated = FALSE;
        for (i = 0; i < MAX_CONNECTIONS; i++) {
            if (connections[i].isActive &&
                connections[i].state != LISTENING &&
                connections[i].src_port == localPort) {
                connections[i].consumerPaused = paused;
                updated = TRUE;
                dbg(TRANSPORT_CHANNEL, "node=%u CONSUMER_PAUSED=%u port=%u\n",
                    TOS_NODE_ID, paused, localPort);
            }
        }
        return updated ? SUCCESS : FAIL;
    }

  

    void makeSegment(transport* Segment, uint8_t src_port, uint8_t dest_port, uint8_t seq, uint8_t ack, uint8_t flag, uint8_t* payload, uint8_t length){
        Segment->src_port = src_port;
        Segment->dest_port = dest_port;
        Segment->seq = seq;
        Segment->ack = ack;
        Segment->flag = flag;
        memcpy(Segment->payload, payload, length);
    }

    void makePack(pack *Package, uint16_t src, uint16_t dest, uint16_t TTL, uint16_t origin, uint16_t protocol, uint16_t seq, uint8_t* payload, uint8_t length){
        Package->src = src;
        Package->dest = dest;
        Package->TTL = TTL;
        Package->seq = seq;
        Package->origin = origin;
        Package->protocol = protocol;
        memcpy(Package->payload, payload, length);
   }

}


