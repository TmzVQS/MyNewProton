// Subset of Proton's OpenPGP FFI (proton-crypto-ffi, MIT), which the Proton
// Drive SDK "-rust" build links in. Only what MyNewProton needs to unlock the
// account keys before handing them to the SDK.
#ifndef PROTON_CRYPTO_H
#define PROTON_CRYPTO_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

typedef struct {
    const uint8_t *message;   // NULL on success; free with interop_memory_free
    int32_t message_length;
} pc_error;

typedef struct pc_key pc_key;
typedef struct pc_verification_result pc_verification_result;

typedef struct {
    uintptr_t sink;
    int64_t (*write)(uintptr_t sink, const uint8_t *buf, size_t len);
} pc_writer;

typedef struct {
    size_t decryption_keys_len;
    size_t verification_keys_len;
    size_t password_len;
    size_t detached_sig_len;
    bool has_session_key;
    bool has_verification_context;
    bool has_verification_time;
    bool utf8;
    bool detached_sig_is_encrypted;
    bool detached_sig_is_armored;
    const pc_key *const *decryption_keys;
    const pc_key *const *verification_keys;
    const void *session_key;
    const void *verification_context;
    uint64_t verification_time;
    const uint8_t *password;
    const uint8_t *detached_sig;
} pc_decryption_parameters;

typedef struct {
    bool has_verification_result;
    pc_verification_result *verification_result;
    pc_writer plaintext_buffer;
} pc_plaintext_result;

// encoding: 0 armored, 1 binary, 2 auto
pc_error pgp_private_key_import_unlock(const uint8_t *key, size_t key_len,
                                       const uint8_t *passphrase, size_t passphrase_len,
                                       uint8_t encoding, pc_key **out_private_key);
pc_error pgp_private_key_import(const uint8_t *key, size_t key_len, uint8_t encoding,
                                pc_key **out_private_key);
pc_error pgp_public_key_import(const uint8_t *key, size_t key_len, uint8_t encoding,
                               pc_key **out_public_key);
pc_error pgp_key_export(const pc_key *key, bool force_public, bool armored, pc_writer writer);
void pgp_key_destroy(pc_key *key);

pc_error pgp_decrypt(const pc_decryption_parameters *parameters,
                     const uint8_t *body, size_t body_len, uint8_t encoding,
                     pc_plaintext_result *result);
pc_error pgp_verification_result_error(const pc_verification_result *handle, int32_t *signature_status);
void pgp_verification_result_destroy(pc_verification_result *handle);

void interop_memory_free(void *ptr);

#endif
