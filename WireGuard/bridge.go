package main

/*
#include <stdint.h>
#include <stdbool.h>
*/
import "C"

import "unsafe"

var localPeer peer

//export locus_wg_start
func locus_wg_start(serverPrivate, clientPublic *C.uint8_t) C.int32_t {
	if serverPrivate == nil || clientPublic == nil {
		return 1
	}
	// Copy both inputs; Swift's buffers are valid only for this call.
	server := *(*[32]byte)(unsafe.Pointer(serverPrivate))
	client := *(*[32]byte)(unsafe.Pointer(clientPublic))
	return C.int32_t(localPeer.start(server, client))
}

//export locus_wg_stop
func locus_wg_stop() { localPeer.stop() }

//export locus_wg_ready
func locus_wg_ready() C.bool { return C.bool(localPeer.ready()) }

func main() {}
