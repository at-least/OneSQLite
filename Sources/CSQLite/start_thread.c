#include "start_thread.h"

#include <pthread.h>

int csqlite_start_thread(size_t stack_size, void *(*run)(void *), void *context) {
  pthread_attr_t attributes;
  int refusal = pthread_attr_init(&attributes);
  if (refusal != 0) return refusal;
  refusal = pthread_attr_setstacksize(&attributes, stack_size);
  if (refusal == 0) refusal = pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
  pthread_t thread;
  if (refusal == 0) refusal = pthread_create(&thread, &attributes, run, context);
  pthread_attr_destroy(&attributes);
  return refusal;
}
