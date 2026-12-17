#pragma once
#ifdef __cplusplus
extern "C" {
#endif
int live_init(const char *library, unsigned scene, unsigned width, unsigned height);
void live_close(void);
unsigned live_step(unsigned tick);
unsigned live_generation(void);
unsigned live_calls(void);
const void *live_records(void);
const char *live_metric(void);
const char *live_label(void);
int live_offer(const unsigned char packet[96], unsigned char ack[96]);
int live_deliver(const unsigned char *packet, unsigned total_len, unsigned char ack[96]);
double live_transfer_ms(void);
int live_begin(int fd);
int live_end(int fd);
int live_connect(unsigned port);
int live_exchange(int fd);
#ifdef __cplusplus
}
#endif
