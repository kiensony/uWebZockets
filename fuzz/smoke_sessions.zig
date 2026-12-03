const target = @import("fuzz_support").fuzz_session_envelope;

pub fn main() void {
    target.fuzz_one("");
    target.fuzz_one("AQ");
    target.fuzz_one(&target.minimum_envelope);
}
