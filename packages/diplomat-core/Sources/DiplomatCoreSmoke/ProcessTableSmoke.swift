import Foundation
import DiplomatCore

func processTableSmoke() {
    section("process table")
    let dump = """
      701 ttys001    03:07 claude Review PR #436
      702 ??      2-00:00:10 /usr/libexec/secinitd
      703 ttys003 01:02:03 /Applications/My App.app/run --flag
      704 ttys004    junk claude
      705 ttys005    00:09
    """
    let table = ProcessTable.parse(dump)
    check(table == [
        701: .init(tty: "ttys001", elapsed: 187, isAgent: true),
        702: .init(tty: "", elapsed: 172_810, isAgent: false),
        703: .init(tty: "ttys003", elapsed: 3723, isAgent: false),
    ], "the lines that parse, each as its row: \(table)")
    var asked: [String] = []
    let mine = ProcessTable.parse(dump) { asked.append($0); return $0.hasSuffix("--flag") }
    check(mine.filter(\.value.isAgent).keys.sorted() == [703], "the caller's own idea of an agent")
    check(asked == ["claude Review PR #436", "/usr/libexec/secinitd", "/Applications/My App.app/run --flag"],
          "asked of each whole command: \(asked)")
}
