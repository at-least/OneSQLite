#include <stddef.h>

// In C, as Swift is given pthread_create by another signature on each system.
// Returns 0, or the errno by which the system started no thread. Nobody joins
// the thread: its end gives back what the system holds of it.
int csqlite_start_thread(size_t stack_size, void *(*run)(void *), void *context);
