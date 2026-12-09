#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509v3.h>

static inline uint64_t zigexec_ssl_op_no_renegotiation(void) {
    return SSL_OP_NO_RENEGOTIATION;
}
