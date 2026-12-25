// Single-threaded Lambda runtime. Reset options between calls but retain the
// connection pool. Credentials stay in-process and never enter argv or logs.
#include <curl/curl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct buffer { unsigned char *data; size_t used, size; };

static size_t append(char *ptr, size_t size, size_t count, void *opaque) {
    struct buffer *b = opaque;
    if (!size || count > (b->size - b->used) / size) return 0;
    size_t n = size * count;
    memcpy(b->data + b->used, ptr, n);
    b->used += n;
    return n;
}

static int header(struct curl_slist **list, const char *s) {
    struct curl_slist *next = curl_slist_append(*list, s);
    if (!next) return 0;
    *list = next;
    return 1;
}

#define SET(k, v) do { if (curl_easy_setopt(client, CURLOPT_##k, (v)) != CURLE_OK) goto done; } while (0)
#define FORMAT(buf, ...) do { if ((size_t)snprintf(buf, sizeof buf, __VA_ARGS__) >= sizeof buf) goto done; } while (0)

uint64_t boiler_request(const char *action, const unsigned char *body, size_t len,
                        unsigned char *out, size_t cap, uint64_t *status) {
    static CURL *client;
    struct buffer b = { out, 0, cap };
    struct curl_slist *headers = NULL;
    char url[512], signing[128], target[128], token[16384];
    long code = 0;
    *status = 0;
    if (!client && !(client = curl_easy_init())) return 0;
    int runtime = action[0] == '/';
    int next = !strcmp(action, "/next");
    SET(NOPROXY, "*");
    SET(WRITEFUNCTION, append);
    SET(WRITEDATA, &b);
    SET(CONNECTTIMEOUT, 5L);
    if (!next) {
        SET(TIMEOUT, 15L);
        SET(POSTFIELDSIZE_LARGE, (curl_off_t)len);
        SET(POSTFIELDS, len ? (const char *)body : "");
    }
    if (runtime) {
        const char *endpoint = getenv("AWS_LAMBDA_RUNTIME_API");
        if (!endpoint) goto done;
        FORMAT(url, "http://%s/2018-06-01/runtime/invocation%s", endpoint, action);
        if (!next && !header(&headers, "Content-Type: application/json")) goto done;
    } else {
        const char *region = getenv("AWS_REGION"), *key = getenv("AWS_ACCESS_KEY_ID");
        const char *secret = getenv("AWS_SECRET_ACCESS_KEY"), *session = getenv("AWS_SESSION_TOKEN");
        if (!region || !*region || !key || !secret) goto done;
        int dynamo = !strcmp(action, "GetItem") || !strcmp(action, "PutItem");
        const char *service = dynamo ? "dynamodb" : "ec2";
        FORMAT(url, "https://%s.%s.amazonaws.com/", service, region);
        FORMAT(signing, "aws:amz:%s:%s", region, service);
        SET(AWS_SIGV4, signing);
        SET(USERNAME, key);
        SET(PASSWORD, secret);
        if (session && *session) {
            FORMAT(token, "X-Amz-Security-Token: %s", session);
            if (!header(&headers, token)) goto done;
        }
        if (dynamo) {
            FORMAT(target, "X-Amz-Target: DynamoDB_20120810.%s", action);
            if (!header(&headers, target) || !header(&headers, "Content-Type: application/x-amz-json-1.0")) goto done;
        } else if (!header(&headers, "Content-Type: application/x-www-form-urlencoded")) goto done;
    }
    SET(URL, url);
    SET(HTTPHEADER, headers);
    if (curl_easy_perform(client) != CURLE_OK ||
        curl_easy_getinfo(client, CURLINFO_RESPONSE_CODE, &code) != CURLE_OK) goto done;
    if (next) {
        const char *names[] = {"Lambda-Runtime-Aws-Request-Id", "Lambda-Runtime-Invoked-Function-Arn"};
        for (size_t i = 0; i < sizeof names / sizeof *names; ++i) {
            struct curl_header *field = NULL;
            if (curl_easy_header(client, names[i], 0, CURLH_HEADER, -1, &field) != CURLHE_OK ||
                !append("\036", 1, 1, &b) || !append(field->value, 1, strlen(field->value), &b)) goto done;
        }
    }
    *status = (uint64_t)code;
done:
    curl_easy_reset(client);
    curl_slist_free_all(headers);
    return b.used;
}
