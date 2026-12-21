import DiplomatCore
import Foundation

// PARITY: diplomat-platform/linux/tests/test_own_threads.py drives the same configs through
// the CLI.
func ownThreadsSmoke() throws {
    section("own threads only: the prompts")
    let rule = "Review threads others started are theirs to answer"
    func prompts(_ others: Bool) -> [(String, String)] {
        func cfg(_ target: PRTarget, _ author: SpecificAuthor = .unknown) -> ReviewConfig {
            ReviewConfig(depth: "standard", target: target, username: "someuser", me: "latekvo",
                         replyToReviews: others, specificPR: target == .specific ? "440" : "",
                         specificAuthor: author)
        }
        return [("my sweep", cfg(.mine).buildPrompt()), ("their sweep", cfg(.someone).buildPrompt()),
                ("my PR", cfg(.specific, .mine).buildPrompt()),
                ("their PR", cfg(.specific, .theirs).buildPrompt()),
                ("a PR of unknown author", cfg(.specific).buildPrompt())]
    }
    for (label, p) in prompts(false) {
        check(p.contains(rule) && p.contains("its first comment is by @latekvo"),
              "\(label): off, the prompt keeps the run off threads others started")
    }
    for (label, p) in prompts(true) { check(!p.contains(rule), "\(label): on, it carries no such rule") }
    check(ReviewConfig(me: "latekvo").buildPrompt().contains(rule), "a config is off unless told otherwise")
    // CASE B is the last section of the gated prompt: the rule sits before the split, for both.
    let gated = prompts(false)[4].1
    check(gated.range(of: rule)!.lowerBound < gated.range(of: "▸ CASE A")!.lowerBound,
          "the gated prompt's rule precedes the split")

    section("own threads only: a queued config")
    // A config queued before the switch existed spelled it `replyToReviews`, true by default.
    var legacy = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(ReviewConfig(
        depth: "deep", target: .specific, me: "latekvo", replyToReviews: true, specificPR: "440",
        specificAuthor: .mine))) as? [String: Any] ?? [:]
    check(legacy.removeValue(forKey: "othersThreads") as? Bool == true, "the switch is stored as othersThreads")
    legacy["replyToReviews"] = true
    let decoded = try JSONDecoder().decode(ReviewConfig.self,
                                           from: try JSONSerialization.data(withJSONObject: legacy))
    check(!decoded.replyToReviews, "a review queued before the switch existed runs with it off")
    var on = decoded
    on.replyToReviews = true
    let again = try JSONDecoder().decode(ReviewConfig.self, from: try JSONEncoder().encode(on))
    check(again.replyToReviews && again == on, "a run's choice to answer them survives the queue")

    section("own threads only: the !Diplomat prompt")
    var ask = CommandConfig(number: 337, onPR: true, url: "https://github.com/acme/widget/pull/337",
                            comments: [CommandComment(url: "https://github.com/acme/widget/pull/337#discussion_r1",
                                                      body: "!Diplomat fix", path: "a.swift", line: 3,
                                                      createdAt: "2026-12-21T00:00:00Z")])
    let off = ask.buildPrompt()
    check(off.contains(rule) && off.range(of: "reply to each comment")!.lowerBound < off.range(of: rule)!.lowerBound,
          "off, a command may answer my comment but nothing else in another's thread")
    ask.othersThreads = true
    check(!ask.buildPrompt().contains(rule), "on, it carries no such rule")
    let stored = CommandConfig(number: ask.number, onPR: true, url: ask.url, comments: ask.comments)
    let sorted = JSONEncoder()
    sorted.outputFormatting = .sortedKeys
    check(try sorted.encode(ask) == (try sorted.encode(stored)),
          "the switch is read when the prompt is built, never stored with the ask")
    print("own-threads assertions passed")
}
