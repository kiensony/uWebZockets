const target = @import("fuzz_support").fuzz_jwt;

export fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) callconv(.c) c_int {
    target.fuzz_one(data[0..size]);
    return 0;
}
