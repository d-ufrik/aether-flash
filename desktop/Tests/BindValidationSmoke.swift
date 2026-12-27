import Foundation

@main
struct BindValidationSmoke {
    static func main() {
        let cases: [(String, Bool, Bool)] = [
            ("127.0.0.1:8281", false, true), ("127.0.0.2:1234", false, true),
            ("[::1]:8281", false, true), ("[0:0::1]:8281", false, true), ("0.0.0.0:8281", false, false),
            ("0.0.0.0:8281", true, true), ("[::]:8281", true, true),
            ("192.168.1.2:1234", false, false), ("localhost:8281", true, false),
            ("127.0.0.1:0", false, false), ("127.0.0.1:65536", true, false),
            ("[::1]:", false, false), ("[::1]", false, false), ("bad", true, false)
        ]
        for (address, allowLAN, expected) in cases {
            precondition(RouterProcess.validateBind(address, allowLAN: allowLAN) == expected, "unexpected validation: \(address)")
        }
        print("PASS: \(cases.count) bind validation cases")
    }
}
