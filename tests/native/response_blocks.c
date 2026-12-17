#include <assert.h>
#include "../../req/_transports/_curl.c"

int main(void) {
    Pool pool = {0};
    Transfer t = {.pool = &pool, .error = -1};
    char first[] = "first";
    char second[] = "second";
    const unsigned char *block = NULL;

    /* A stream must not release its pool slot before the first pull. */
    assert(on_body(first, 1, 5, &t) == CURL_WRITEFUNC_PAUSE);
    assert(t.paused && !t.body_size);
    t.paused = 0;
    t.prefetch = 1;
    assert(on_body(first, 1, 5, &t) == 5);
    assert(on_body(second, 1, 6, &t) == CURL_WRITEFUNC_PAUSE);
    assert(req_transfer_read_block(&t, &block) == 5);
    assert(block == t.body && !memcmp(block, "first", 5));

    /* A partial consumer can hand the rest of the block to a full read. */
    t.paused = 0;
    assert(on_body(second, 1, 6, &t) == 6);
    unsigned char prefix[2];
    assert(req_transfer_read_raw(&t, prefix, 2) == 2);
    assert(!memcmp(prefix, "se", 2));
    t.done = 1;
    assert(req_transfer_read_block(&t, &block) == 4);
    assert(block == t.body + 2 && !memcmp(block, "cond", 4));
    assert(req_transfer_read_block(&t, &block) == 0);
    assert(!t.decoded_block);
    t.error = 3;
    assert(req_transfer_read_block(&t, &block) == -4);

    /* Only the final response's initial headers select the decoder. */
    char encoding[] = "cOnTeNt-EnCoDiNg: gzip\r\n";
    char status[] = "HTTP/1.1 200 OK\r\n";
    assert(on_headers(encoding, 1, strlen(encoding), &t) == strlen(encoding));
    assert(t.has_encoding);
    assert(on_headers(status, 1, strlen(status), &t) == strlen(status));
    assert(!t.has_encoding);
    t.header_ready = 1;
    assert(on_headers(encoding, 1, strlen(encoding), &t) == strlen(encoding));
    assert(!t.has_encoding);
    free(t.headers);
    puts("Verified response prefetch, block ownership and decoder selection");
    return 0;
}
