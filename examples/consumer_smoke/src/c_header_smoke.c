#include "burin.h"
#include "burin_instance.h"
#include <stddef.h>

_Static_assert(sizeof(BurinInstance) == 128, "BurinInstance must remain 128 bytes");

uint32_t consumer_smoke_instance_kind_rect(void) {
    return BURIN_INSTANCE_KIND_RECT;
}
