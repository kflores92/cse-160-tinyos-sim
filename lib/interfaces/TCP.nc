#include "../../includes/channels.h"
#include "../../includes/packet.h"
#include "../../includes/protocol.h"
#include "../../includes/socket.h"
#include "../../includes/connection.h"

interface TCP {
    command void start();

    command error_t startServer(uint8_t listenPort);

    command error_t startClient(uint16_t destAddr, uint8_t srcPort, uint8_t destPort, uint16_t transferBytes);
    command error_t stateChange(uint8_t flag, uint8_t port);
    command error_t sendSetup(uint8_t* payload, uint8_t dest, uint8_t src_port, uint8_t dest_port);
    command error_t sendData(uint8_t* payload, uint8_t len, uint8_t dest, uint8_t port);
    command error_t processData(uint8_t* payload, uint8_t port);
    command error_t closeClient(uint16_t destAddr, uint8_t srcPort, uint8_t destPort);
    command error_t setConsumerPaused(uint8_t localPort, bool paused);
}