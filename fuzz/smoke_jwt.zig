const target = @import("fuzz_support").fuzz_jwt;

pub fn main() void {
    target.fuzz_one("eyJhbGciOiJIUzI1NiJ9.e30.AA");
    target.fuzz_one("{\"exp\":10,\"sub\":\"reader\"}");
    target.fuzz_one("{\"aud\":[\"a\",\"b\"],\"iss\":\"example.test\"}");
    target.fuzz_one("{\"exp\":10,");
}
