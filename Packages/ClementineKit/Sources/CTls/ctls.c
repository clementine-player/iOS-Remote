#include "ctls.h"

#include <limits.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct ctls_session {
  SSL_CTX* ctx;
  SSL* ssl;
  uint8_t* key;
  size_t key_length;
  uint8_t* identity;
  size_t identity_length;
  char error[256];
};

// One suite, as Clementine's: it hashes with SHA-256, as every key is used with, and is quick
// without AES instructions.
static const char kCipherSuites[] = "TLS_CHACHA20_POLY1305_SHA256";
// A key share for each, so a Clementine whose OpenSSL has no ML-KEM (before 3.5) needs no second
// round trip. Strongest first, as TlsGroups.byStrength in Swift ranks them for re-keying.
static const char kGroups[] = "*X25519MLKEM768:*X25519";
// TLS_CHACHA20_POLY1305_SHA256: the suite a key's session names, for its hash.
static const unsigned char kKeySuite[] = {0x13, 0x03};

static SSL_SESSION* NewKeySession(SSL* ssl, const ctls_session* s) {
  const SSL_CIPHER* cipher = SSL_CIPHER_find(ssl, kKeySuite);
  if (cipher == NULL) return NULL;
  SSL_SESSION* session = SSL_SESSION_new();
  if (session == NULL) return NULL;
  if (!SSL_SESSION_set1_master_key(session, s->key, s->key_length) ||
      !SSL_SESSION_set_cipher(session, cipher) ||
      !SSL_SESSION_set_protocol_version(session, TLS1_3_VERSION)) {
    SSL_SESSION_free(session);
    return NULL;
  }
  return session;
}

// The client's key. OpenSSL takes the session it returns.
static int UseKey(SSL* ssl, const EVP_MD* md, const unsigned char** id, size_t* id_length,
                  SSL_SESSION** session) {
  const ctls_session* s = SSL_get_app_data(ssl);
  *session = NULL;
  // After a HelloRetryRequest OpenSSL asks again, with the chosen suite's hash.
  if (md != NULL && !EVP_MD_is_a(md, "SHA256")) return 1;
  SSL_SESSION* key = NewKeySession(ssl, s);
  if (key == NULL) return 0;
  *session = key;
  *id = s->identity;
  *id_length = s->identity_length;
  return 1;
}

// The server's key, for its identity only: any other gets none, which fails the handshake.
static int FindKey(SSL* ssl, const unsigned char* id, size_t id_length, SSL_SESSION** session) {
  const ctls_session* s = SSL_get_app_data(ssl);
  *session = NULL;
  if (id_length != s->identity_length || memcmp(id, s->identity, id_length) != 0) return 1;
  *session = NewKeySession(ssl, s);
  return *session != NULL;
}

static uint8_t* Copy(const uint8_t* data, size_t length) {
  uint8_t* copy = malloc(length > 0 ? length : 1);
  if (copy != NULL && length > 0) memcpy(copy, data, length);
  return copy;
}

static ctls_session* New(int server, const uint8_t* key, size_t key_length,
                         const uint8_t* identity, size_t identity_length) {
  ctls_session* s = calloc(1, sizeof(*s));
  if (s == NULL) return NULL;
  s->key = Copy(key, key_length);
  s->key_length = key_length;
  s->identity = Copy(identity, identity_length);
  s->identity_length = identity_length;
  s->ctx = SSL_CTX_new(server ? TLS_server_method() : TLS_client_method());
  if (s->key == NULL || s->identity == NULL || s->ctx == NULL ||
      !SSL_CTX_set_min_proto_version(s->ctx, TLS1_3_VERSION) ||
      !SSL_CTX_set_max_proto_version(s->ctx, TLS1_3_VERSION) ||
      !SSL_CTX_set_ciphersuites(s->ctx, kCipherSuites) ||
      !SSL_CTX_set1_groups_list(s->ctx, kGroups)) {
    ctls_free(s);
    return NULL;
  }
  // The key authenticates every connection: no tickets to resume with.
  SSL_CTX_set_options(s->ctx, SSL_OP_NO_TICKET);
  SSL_CTX_set_session_cache_mode(s->ctx, SSL_SESS_CACHE_OFF);
  if (server) {
    SSL_CTX_set_num_tickets(s->ctx, 0);
    SSL_CTX_set_verify(s->ctx, SSL_VERIFY_NONE, NULL);
    SSL_CTX_set_psk_find_session_callback(s->ctx, FindKey);
  } else {
    // With nothing to verify a certificate against, a server that sends one instead of taking
    // the key fails the handshake.
    SSL_CTX_set_verify(s->ctx, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_psk_use_session_callback(s->ctx, UseKey);
  }

  s->ssl = SSL_new(s->ctx);
  BIO* in = BIO_new(BIO_s_mem());
  BIO* out = BIO_new(BIO_s_mem());
  if (s->ssl == NULL || in == NULL || out == NULL) {
    BIO_free(in);
    BIO_free(out);
    ctls_free(s);
    return NULL;
  }
  // Nothing to read yet is "try again", not the end of the connection.
  BIO_set_mem_eof_return(in, -1);
  BIO_set_mem_eof_return(out, -1);
  SSL_set_bio(s->ssl, in, out);
  SSL_set_app_data(s->ssl, s);
  if (server) {
    SSL_set_accept_state(s->ssl);
  } else {
    SSL_set_connect_state(s->ssl);
  }
  return s;
}

ctls_session* ctls_client_new(const uint8_t* key, size_t key_length, const uint8_t* identity,
                              size_t identity_length) {
  return New(0, key, key_length, identity, identity_length);
}

ctls_session* ctls_server_new(const uint8_t* key, size_t key_length, const uint8_t* identity,
                              size_t identity_length) {
  return New(1, key, key_length, identity, identity_length);
}

void ctls_free(ctls_session* s) {
  if (s == NULL) return;
  SSL_free(s->ssl);
  SSL_CTX_free(s->ctx);
  if (s->key != NULL) {
    OPENSSL_cleanse(s->key, s->key_length);
    free(s->key);
  }
  free(s->identity);
  free(s);
}

void ctls_feed(ctls_session* s, const uint8_t* data, size_t length) {
  BIO* in = SSL_get_rbio(s->ssl);
  while (length > 0) {
    const int chunk = length > INT_MAX ? INT_MAX : (int)length;
    const int written = BIO_write(in, data, chunk);
    if (written <= 0) return;
    data += written;
    length -= (size_t)written;
  }
}

size_t ctls_output_length(const ctls_session* s) {
  return BIO_ctrl_pending(SSL_get_wbio(s->ssl));
}

size_t ctls_take_output(ctls_session* s, uint8_t* buffer, size_t capacity) {
  const int chunk = capacity > INT_MAX ? INT_MAX : (int)capacity;
  const int taken = BIO_read(SSL_get_wbio(s->ssl), buffer, chunk);
  return taken > 0 ? (size_t)taken : 0;
}

// What a failed call returned means, keeping OpenSSL's reason for ctls_last_error.
static ctls_status Status(ctls_session* s, int result) {
  const int error = SSL_get_error(s->ssl, result);
  if (error == SSL_ERROR_WANT_READ) return CTLS_WANT_INPUT;
  if (error == SSL_ERROR_ZERO_RETURN) return CTLS_CLOSED;
  const unsigned long reason = ERR_peek_last_error();
  if (reason != 0) {
    ERR_error_string_n(reason, s->error, sizeof(s->error));
  } else {
    snprintf(s->error, sizeof(s->error), "SSL error %d", error);
  }
  ERR_clear_error();
  // OpenSSL reports an alert from the other side as SSL_AD_REASON_OFFSET plus its number.
  const int code = ERR_GET_REASON(reason);
  if (ERR_GET_LIB(reason) == ERR_LIB_SSL && code >= SSL_AD_REASON_OFFSET &&
      code < SSL_AD_REASON_OFFSET + 256) {
    return CTLS_REFUSED;
  }
  return CTLS_FAILED;
}

ctls_status ctls_handshake(ctls_session* s) {
  ERR_clear_error();
  const int result = SSL_do_handshake(s->ssl);
  if (result != 1) return Status(s, result);
  // The key, not a certificate, has to be what the other side proved it has.
  if (!SSL_session_reused(s->ssl) || SSL_version(s->ssl) != TLS1_3_VERSION) {
    snprintf(s->error, sizeof(s->error), "handshake finished without the key");
    return CTLS_FAILED;
  }
  return CTLS_OK;
}

ctls_status ctls_write(ctls_session* s, const uint8_t* data, size_t length) {
  if (length == 0) return CTLS_OK;
  ERR_clear_error();
  size_t written = 0;
  // Into memory, so it takes it all.
  const int result = SSL_write_ex(s->ssl, data, length, &written);
  return result == 1 ? CTLS_OK : Status(s, result);
}

ctls_status ctls_read(ctls_session* s, uint8_t* buffer, size_t capacity, size_t* read) {
  *read = 0;
  ERR_clear_error();
  const int result = SSL_read_ex(s->ssl, buffer, capacity, read);
  return result == 1 ? CTLS_OK : Status(s, result);
}

void ctls_last_error(const ctls_session* s, char* buffer, size_t capacity) {
  if (capacity == 0) return;
  snprintf(buffer, capacity, "%s", s->error);
}

const char* ctls_group(const ctls_session* s) {
  if (!SSL_is_init_finished(s->ssl)) return "";
  const char* name = SSL_get0_group_name(s->ssl);
  return name != NULL ? name : "";
}
