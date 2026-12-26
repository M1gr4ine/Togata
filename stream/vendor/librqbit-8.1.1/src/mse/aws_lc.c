// Togata: ABI boundary for AWS-LC's legacy BitTorrent wire operations.
// The standard MSE group is fixed by the peer protocol, never supplied by a peer.
#include <openssl/bn.h>
#include <openssl/dh.h>
#include <openssl/mem.h>
#include <openssl/rc4.h>

DH *rqbit_dh_start(uint8_t public_key[96]) {
    static const char group[] =
        "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1"
        "29024E088A67CC74020BBEA63B139B22514A08798E3404DD"
        "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245"
        "E485B576625E7EC6F44C42E9A63A36210000000000090563";
    DH *dh = DH_new();
    BIGNUM *p = NULL;
    BIGNUM *g = BN_new();
    if (!dh || !g || BN_hex2bn(&p, group) != 192 || !BN_set_word(g, DH_GENERATOR_2)
        || !DH_set0_pqg(dh, p, NULL, g)) {
        BN_free(p);
        BN_free(g);
        DH_free(dh);
        return NULL;
    }
    // DH_set0_pqg took ownership of both parameters.
    if (DH_size(dh) != 96 || !DH_generate_key(dh)
        || !BN_bn2bin_padded(public_key, 96, DH_get0_pub_key(dh))) {
        DH_free(dh);
        return NULL;
    }
    return dh;
}

int rqbit_dh_finish(DH *dh, const uint8_t peer[96], uint8_t secret[96]) {
    BIGNUM *key = BN_bin2bn(peer, 96, NULL);
    int errors = 0;
    int ok = key && DH_check_pub_key(dh, key, &errors) && !errors
        && DH_compute_key_padded(secret, key, dh) == 96;
    BN_free(key);
    return ok;
}

void rqbit_dh_free(DH *dh) {
    DH_free(dh);
}

RC4_KEY *rqbit_rc4_start(const uint8_t key[20]) {
    RC4_KEY *cipher = OPENSSL_malloc(sizeof(RC4_KEY));
    if (cipher) {
        uint8_t discard[1024] = {0};
        RC4_set_key(cipher, 20, key);
        RC4(cipher, sizeof(discard), discard, discard);
        OPENSSL_cleanse(discard, sizeof(discard));
    }
    return cipher;
}

void rqbit_rc4_apply(RC4_KEY *cipher, uint8_t *data, size_t len) {
    RC4(cipher, len, data, data);
}

void rqbit_rc4_free(RC4_KEY *cipher) {
    OPENSSL_clear_free(cipher, sizeof(RC4_KEY));
}
