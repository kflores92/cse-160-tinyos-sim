#include "../../includes/channels.h"
#include "../../includes/packet.h"
#include "../../includes/protocol.h"
#include "../../includes/connection.h"

module TinynetP {
    provides interface Tinynet;

    uses interface SimpleSend as Sender;
    uses interface Packet;
    uses interface DVRouting;
}

implementation {

    typedef struct drop_rule {
        bool enabled;
        uint16_t dropAtNode;     // 0 = any node
        uint16_t matchSrc;       // 0 = any IP src
        uint16_t matchDest;      // 0 = any IP dest
        uint8_t matchFlags;      // exact tcp_hdr->flags (e.g., DATA_FLAG, ACK_FLAG, SYN_FLAG)
        uint16_t matchSeq;       // 0 = wildcard
        uint16_t matchAck;       // 0 = wildcard
        uint8_t targetCount;     // drop on the Nth match (1 = first match)
        uint8_t seenCount;
    } drop_rule;

    // Disabled by default for baseline runs
    drop_rule dropCfg = { FALSE, 2, 1, 4, ACK_FLAG, 0, 0, 3, 0 };

    bool shouldDropForTest(pack* myMsg) {
        tcp_hdr* seg;
        if (!dropCfg.enabled || myMsg->protocol != PROTOCOL_TCP) {
            return FALSE;
        }
        if (dropCfg.dropAtNode != 0 && TOS_NODE_ID != dropCfg.dropAtNode) {
            return FALSE;
        }
        if (dropCfg.matchSrc != 0 && myMsg->src != dropCfg.matchSrc) {
            return FALSE;
        }
        if (dropCfg.matchDest != 0 && myMsg->dest != dropCfg.matchDest) {
            return FALSE;
        }

        seg = (tcp_hdr*) myMsg->payload;
        if (dropCfg.matchFlags != 0 && seg->flags != dropCfg.matchFlags) {
            return FALSE;
        }
        if (dropCfg.matchSeq != 0 && seg->seqNum != dropCfg.matchSeq) {
            return FALSE;
        }
        if (dropCfg.matchAck != 0 && seg->AckSeqNum != dropCfg.matchAck) {
            return FALSE;
        }

        dropCfg.seenCount++;
        if (dropCfg.seenCount == dropCfg.targetCount) {
            dbg(TRANSPORT_CHANNEL,
                "TEST_DROP node=%u src=%u dest=%u flag=%u seq=%u ack=%u wnd=%u occ=%u\n",
                TOS_NODE_ID, myMsg->src, myMsg->dest, seg->flags,
                seg->seqNum, seg->AckSeqNum, seg->advertisedWindow, dropCfg.seenCount);
            return TRUE;
        }
        return FALSE;
    }

    void makePack(pack *Package, uint16_t origin, uint16_t src, uint16_t dest, uint16_t TTL, uint16_t protocol, uint16_t seq, uint8_t* payload, uint8_t length);

    uint16_t mySeq;
    uint8_t nextHop;

    pack* outgoingPack;

    command error_t Tinynet.send(pack* msg, uint16_t dest){
        dbg(ROUTING_CHANNEL, "FORWARD_IP STARTED on node %d\n", TOS_NODE_ID);

        nextHop = call DVRouting.getRouting(dest);

        if(nextHop != INF && nextHop != 0){
            message_t localOutgoingMsg;
            outgoingPack = (pack*) call Packet.getPayload(&localOutgoingMsg, sizeof(pack));

            if(outgoingPack != NULL){

                makePack(
                    outgoingPack,
                    msg->origin,
                    msg->src,
                    msg->dest,
                    msg->TTL,
                    msg->protocol,
                    msg->seq,
                    msg->payload,
                    PACKET_MAX_PAYLOAD_SIZE
                );
                

                if (call Sender.send(*outgoingPack, nextHop) == SUCCESS){
                    dbg(ROUTING_CHANNEL, "Sending to nextHop=%u from node=%d (dest=%u)\n",
                        nextHop, TOS_NODE_ID, dest);
                    return SUCCESS;
                }
                else{
                    dbg(ROUTING_CHANNEL, "Failed to send packet to next hop!\n");
                    return FAIL;
                }

            }

        }else {
            return FAIL;
        }

        return FAIL;

    }

    

    command message_t* Tinynet.forwardIP(message_t* msg, void* payload, uint8_t len){
        uint8_t* ptr_payload;
        const char* ack = "ACK";
        dbg(ROUTING_CHANNEL, "FORWARD_IP CALLED on node %d\n", TOS_NODE_ID);

        if(len==sizeof(pack)){
            
            pack* myMsg = (pack*) payload;
            pack sendPack;

            if (shouldDropForTest(myMsg)) {
                return msg;
            }

            //Reusing origin as a demux for TCP.
            if(myMsg->dest == TOS_NODE_ID && myMsg->protocol == PROTOCOL_IP && myMsg->origin == PROTOCOL_TCP){
                
                makePack(&sendPack, myMsg->origin, myMsg->dest, myMsg->src, myMsg->TTL, myMsg->protocol, myMsg->seq, myMsg->payload, PACKET_MAX_PAYLOAD_SIZE);
                signal Tinynet.transportPacketRecieve(&sendPack, myMsg->src);
                return msg;

            }else if(myMsg->dest == TOS_NODE_ID && myMsg->protocol == PROTOCOL_IP) {
                //if dest ping
                dbg(ROUTING_CHANNEL, "Packet has reached destination! \n");
                dbg(ROUTING_CHANNEL, "%s\n", myMsg->payload);
                ptr_payload = ack;
                makePack(&sendPack, myMsg->origin, TOS_NODE_ID, myMsg->src, MAX_TTL, PROTOCOL_IPR, myMsg->seq, ptr_payload, PACKET_MAX_PAYLOAD_SIZE);
                call Tinynet.send(&sendPack, myMsg->src);

                

                return msg;

            }else if(myMsg->dest == TOS_NODE_ID && myMsg->protocol == PROTOCOL_IPR){
                //if dest ping reply
                dbg(ROUTING_CHANNEL, "Reply has reached destination! \n");
                dbg(ROUTING_CHANNEL, "%s\n", myMsg->payload);

                


                return msg;

            }else if (myMsg->dest == TOS_NODE_ID && myMsg->protocol == PROTOCOL_TCP) {
                // Hand incoming transport segment up to TCPP
                signal Tinynet.receiveTCP(myMsg);
                return msg;
            }else{
                if(myMsg->TTL <= 1){
                    dbg(ROUTING_CHANNEL, "Packet has expired or been dropped. \n");
                    return msg;
                }
                
                nextHop = call DVRouting.getRouting(myMsg->dest);

                    if (nextHop != INF && nextHop != 0) {
                        message_t localOutgoingMsg;
                        myMsg->TTL = myMsg->TTL - 1;
                        
                        outgoingPack = (pack*) call Packet.getPayload(&localOutgoingMsg, sizeof(pack));
                        makePack(
                            outgoingPack,
                            myMsg->origin,
                            myMsg->src,
                            myMsg->dest,
                            myMsg->TTL,
                            myMsg->protocol,
                            myMsg->seq,
                            (uint8_t*)myMsg->payload,
                            PACKET_MAX_PAYLOAD_SIZE
                        );
                        

                        if(call Sender.send(*outgoingPack, nextHop) == SUCCESS){
                            dbg(ROUTING_CHANNEL, "Forwarding to next hop!\n");

                        }
                        else{
                            dbg(ROUTING_CHANNEL, "Failed to forward packet to next hop!\n");
                        }
                        

                    }
                    else{
                        dbg(ROUTING_CHANNEL, "Packet has been dropped. No route to dest \n");
                    }
                
            }

            return msg;
         }
         
      return msg;
    }
    
    void makePack(pack *Package, uint16_t origin, uint16_t src, uint16_t dest, uint16_t TTL, uint16_t protocol, uint16_t seq, uint8_t* payload, uint8_t length){
      Package->origin = origin;
      Package->src = src;
      Package->dest = dest;
      Package->TTL = TTL;
      Package->seq = seq;
      Package->protocol = protocol;
      memcpy(Package->payload, payload, length);
   }

}