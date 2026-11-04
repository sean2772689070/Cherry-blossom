#include <assert.h>
#define IOConnectCallStructMethod mock_smc_call
#include "../../Sources/CNativeSensors/NativeSensors.c"
#undef IOConnectCallStructMethod

static int metadata_calls, value_calls;
static bool fail_read, short_packet;
static double temperature = 47.5;

kern_return_t mock_smc_call(mach_port_t connection, uint32_t selector,
                           const void *input, size_t input_size,
                           void *output, size_t *output_size) {
    assert(connection == 1 && selector == 2 && input_size == sizeof(SMCPacket));
    const SMCPacket *request = input;
    SMCPacket *response = output;
    memset(response, 0, sizeof(*response));
    if (short_packet) { *output_size = 1; return KERN_SUCCESS; }
    *output_size = sizeof(*response);
    if (request->command == 9) {
        metadata_calls++;
        if (request->key != fourcc("TC0P")) { response->result = 0x84; return KERN_SUCCESS; }
        response->info = (SMCKeyInfo){ .size = 4, .type = fourcc("flt ") };
    } else {
        assert(request->command == 5);
        value_calls++;
        if (fail_read) return kIOReturnNotOpen;
        float value = temperature;
        memcpy(response->bytes, &value, sizeof(value));
    }
    return KERN_SUCCESS;
}

int main(void) {
    MCSMCKey key = {0}; double value = 0;
    assert(mc_smc_key_info(1, "TC0P", &key));
    assert(metadata_calls == 1);
    for (int i = 0; i < 100; i++) {
        assert(mc_smc_read_key(1, &key, &value));
        assert(value == 47.5);
    }
    assert(metadata_calls == 1 && value_calls == 100);
    assert(mc_smc_read(1, "TC0P", &value));
    assert(metadata_calls == 2 && value_calls == 101);
    fail_read = true; assert(!mc_smc_read_key(1, &key, &value)); fail_read = false;
    temperature = NAN; assert(!mc_smc_read_key(1, &key, &value)); temperature = 47.5;
    short_packet = true;
    assert(!mc_smc_key_info(1, "TC0P", &key));
    assert(!mc_smc_read_key(1, &key, &value));
    short_packet = false;
    assert(!mc_smc_key_info(1, "NONE", &key));
    assert(!mc_smc_key_info(0, "TC0P", &key));
    assert(!mc_smc_key_info(1, "LONGKEY", &key));
    key.size = 33; assert(!mc_smc_read_key(1, &key, &value));
    assert(mc_network_interfaces(NULL, 64) == -1);
    puts("Native sensors: cached reads use 101 calls vs 200; malformed/failing reads rejected (no hardware writes)");
}
