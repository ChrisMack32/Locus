#pragma once
#include <stdbool.h>
#include <stdint.h>

// Both arguments point to 32 bytes and are copied before return.
// Returns 0 on start, 1 for bad keys, 2 if the local listener failed.
int32_t locus_wg_start(const uint8_t *server_private, const uint8_t *client_public);
void locus_wg_stop(void);
// A recent WireGuard handshake, not an Apple developer pairing check.
bool locus_wg_ready(void);
