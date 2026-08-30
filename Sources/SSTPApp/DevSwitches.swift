// DevSwitches.swift — development-only UI launch switches.
//
// The launch arguments are read once by main.swift.  Keeping the switches in
// this type gives the views a compile-time false path in a shipped build while
// leaving the opt-in probe build able to open otherwise hard-to-click surfaces.

enum DevSwitches {

    static func opensSettings(arguments: [String]) -> Bool {
#if SSTP_PROBES
        arguments.contains("--ui-settings")
#else
        false
#endif
    }

    static func opensCredentialSheet(arguments: [String]) -> Bool {
#if SSTP_PROBES
        arguments.contains("--ui-sheet-credential")
#else
        false
#endif
    }

    static func opensProfileSheet(arguments: [String]) -> Bool {
#if SSTP_PROBES
        arguments.contains("--ui-sheet") || arguments.contains("--ui-sheet-credential")
#else
        false
#endif
    }
}
