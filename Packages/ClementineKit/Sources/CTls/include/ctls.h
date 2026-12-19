// TLS 1.3 with an external pre-shared key, over OpenSSL, for the connection to Clementine.
//
// A session does no I/O itself: the caller passes it the bytes that arrive from the network
// (ctls_feed), and sends what it has for the network (ctls_take_output). That lets it run over
// an NWConnection. A session is not thread-safe: the caller serializes calls on one.

#ifndef CTLS_H
#define CTLS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ctls_session ctls_session;

typedef enum {
  CTLS_OK = 0,
  // Needs more bytes from the network: feed them, then call again.
  CTLS_WANT_INPUT = 1,
  // The other side closed the connection cleanly (close_notify).
  CTLS_CLOSED = 2,
  // The other side sent an alert: for a handshake, it didn't take the key.
  CTLS_REFUSED = 3,
  // Failed here, without an alert from the other side.
  CTLS_FAILED = 4,
} ctls_status;

// A client that offers `key` under `identity`, as the phone does to Clementine: TLS 1.3 only, a
// key exchange with the key (psk_dhe_ke), X25519MLKEM768 then X25519,
// TLS_CHACHA20_POLY1305_SHA256, no certificates and no session tickets. NULL if OpenSSL couldn't set it up.
ctls_session* ctls_client_new(const uint8_t* key, size_t key_length,
                              const uint8_t* identity, size_t identity_length);

// A server that takes only `key` under `identity`, set up as Clementine's is
// (src/networkremote/pairing/remotetls.cpp): for tests.
ctls_session* ctls_server_new(const uint8_t* key, size_t key_length,
                              const uint8_t* identity, size_t identity_length);

void ctls_free(ctls_session* session);

// Bytes that arrived from the network.
void ctls_feed(ctls_session* session, const uint8_t* data, size_t length);

// Bytes waiting to go to the network, and takes up to `capacity` of them into `buffer`,
// returning how many it took.
size_t ctls_output_length(const ctls_session* session);
size_t ctls_take_output(ctls_session* session, uint8_t* buffer, size_t capacity);

// Takes the handshake as far as it can go: CTLS_OK once it's done, CTLS_WANT_INPUT while it
// waits for the other side. Send the output after every call.
ctls_status ctls_handshake(ctls_session* session);

// Encrypts `length` bytes, for ctls_take_output.
ctls_status ctls_write(ctls_session* session, const uint8_t* data, size_t length);

// Decrypts what's been fed into `buffer`, setting `*read` to how many bytes it wrote:
// CTLS_OK with some, CTLS_WANT_INPUT for none yet. Send the output after every call, as TLS 1.3
// can answer a message here.
ctls_status ctls_read(ctls_session* session, uint8_t* buffer, size_t capacity, size_t* read);

// What went wrong last, from OpenSSL, for the log. Empty if nothing did.
void ctls_last_error(const ctls_session* session, char* buffer, size_t capacity);

// The key exchange group the handshake used, such as "X25519MLKEM768", for the log and tests.
// Empty before the handshake is done.
const char* ctls_group(const ctls_session* session);

#ifdef __cplusplus
}
#endif

#endif  // CTLS_H
