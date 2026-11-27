// GENERATED from the matrix runs' failure lists (fix round 1: t8-gen-known.py; fix round 2 adds
// to it: t8r2-gen-known.py; Task 11b dropped the IS-21, IS-22 and IS-25 entries that no longer fail
// and added IS-26 from its full run, t11b-known.py): every (clause, cell) that failed, with its
// known issue. Do not edit by hand; regenerate from a run.

enum TransitionKnownIssueCells {
    /// "clause|cell" → (issue id, intermittent: it failed in some runs and passed in others).
    static let table: [String: (id: String, intermittent: Bool)] = [
        "requests|meshCore→meshtastic(longFast) senderFlapping online tiny": ("IS-24", true),
        "requests|meshCore→uplink flapping online 2000": ("IS-24", false),
        "requests|meshCore→uplink flapping online 431": ("IS-24", false),
        "requests|meshCore→uplink silentRecently online 431+tiny": ("IS-24", false),
        "requests|uplink→meshCore moved online 431": ("IS-24", false),
        "requests|uplink→meshCore silentLongAgo online 431": ("IS-24", false),
        "requests|uplink→meshCore silentRecently online 431": ("IS-24", false),
        "spacing|ble→meshCore silentRecently online 431+tiny": ("IS-24", false),
        "spacing|ble→meshtastic(longFast) silentRecently online 431+tiny": ("IS-24", false),
        "spacing|meshCore→uplink silentRecently online 431+tiny": ("IS-24", false),
        "spacing|meshtastic(longFast)→uplink silentRecently online 431+tiny": ("IS-24", false),
        "spacing|uplink→meshCore silentRecently online 431+tiny": ("IS-24", false),
        "bound|meshtastic(longFast)→ble flapping online 2000": ("IS-26", false),
        "bound|meshtastic(longFast)→meshCore flapping online 2000": ("IS-26", false),
        "bound|meshtastic(longFast)→rnode flapping online 2000": ("IS-26", false),
        "bound|meshtastic(longFast)→uplink flapping online 2000": ("IS-26", false),
    ]
}
