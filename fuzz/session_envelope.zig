const target = @import("fuzz_support").fuzz_session_envelope;

export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) c_int {
    target.fuzz_one(data[0..size]);
    return 0;
}
