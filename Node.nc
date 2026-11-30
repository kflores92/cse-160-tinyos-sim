/*
 * ANDES Lab - University of California, Merced
 * This class provides the basic functions of a network node.
 *
 * @author UCM ANDES Lab
 * @date   2013/09/03
 *
 */
#include <Timer.h>
#include "includes/command.h"
#include "includes/packet.h"
#include "includes/CommandMsg.h"
#include "includes/sendInfo.h"
#include "includes/channels.h"
#include "includes/protocol.h"
#include "includes/socket.h"
#include "includes/connection.h"

module Node{
   uses interface Boot;

   uses interface SplitControl as AMControl;
   uses interface Receive;

   uses interface SimpleSend as Sender;

   uses interface CommandHandler;

   uses interface NDiscovery;

   uses interface Flooding;
   
   uses interface DVRouting;

   uses interface Tinynet;

   uses interface TCP;
   
   uses interface Transport;
}

implementation{

   // Prototypes
   void makePack(pack *Package, uint16_t origin, uint16_t src, uint16_t dest, uint16_t TTL, uint16_t protocol, uint16_t seq, uint8_t* payload, uint8_t length);

   event void Boot.booted(){
      call AMControl.start();
      dbg(GENERAL_CHANNEL, "Booted\n");
   }

   event void AMControl.startDone(error_t err){
      if(err == SUCCESS){
         dbg(GENERAL_CHANNEL, "Radio On\n");
         call NDiscovery.start();
         dbg(NEIGHBOR_CHANNEL, "Neighbor Discovery Started\n");
         call DVRouting.start();
         dbg(ROUTING_CHANNEL, "Distance Vector Routing Started\n");
         call TCP.start();
         dbg(TRANSPORT_CHANNEL, "TCP Started\n");
      }else{
         //Retry until successful
         call AMControl.start();
      }
   }

   event void AMControl.stopDone(error_t err){
      
   }

   event message_t* Receive.receive(message_t* msg, void* payload, uint8_t len){
         if(len==sizeof(pack)){
            pack* myMsg = (pack*) payload;

            if(myMsg->protocol == PROTOCOL_FLOOD){
               return call Flooding.updateFlood(msg, payload, len);
            }

            if(myMsg->protocol == PROTOCOL_NPKT || myMsg->protocol == PROTOCOL_NPKT_R){
               return call NDiscovery.updateNeighbors(msg, payload, len);
            }

            if(myMsg->protocol == PROTOCOL_DV){
               return call DVRouting.updateRouting(msg, payload, len);
            }

            if(myMsg->protocol == PROTOCOL_IP){
               dbg(ROUTING_CHANNEL, "Caught IP packet\n");
               return call Tinynet.forwardIP(msg, payload, len);
            }

            if(myMsg->protocol == PROTOCOL_IPR){
               dbg(ROUTING_CHANNEL, "Caught IP Reply\n");
               return call Tinynet.forwardIP(msg, payload, len);
            }

            if(myMsg->protocol == PROTOCOL_TCP){
               return call Tinynet.forwardIP(msg, payload, len);
            }

            return msg;
         }
         
      return msg;
   }


   event void CommandHandler.ping(uint16_t destination, uint8_t *payload){
      dbg(TRANSPORT_CHANNEL, "Sending TCP packet\n");
      call TCP.sendSetup(payload, destination, 2, DEFAULT_LISTEN_PORT);
   }

   event void CommandHandler.printNeighbors(){
      call NDiscovery.printNeighbors();
   }

   event void CommandHandler.printRouteTable(){
      call DVRouting.printRoutingTable();
   }

   event void CommandHandler.printLinkState(){

   }

   event void CommandHandler.printDistanceVector(){

   }

   event void CommandHandler.setTestServer(){
      call TCP.startServer(20);
      
   }

   event void CommandHandler.setTestClient(){
      call TCP.startClient(1, 10, 20, 1050);

   }

   event void CommandHandler.setAppServer(){

   }

   event void CommandHandler.setAppClient(){

   }

   event void Tinynet.receiveTCP(pack* msg) {
   }
    
   event void Tinynet.transportPacketRecieve(pack* myMsg, uint16_t src){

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
