import Testing
@testable import CrowEngine

struct EpicCascadeTests {
    static let url = "https://github.com/corveil/crow/issues/1802"

    @Test func theCommandCarriesTheFlagsInOrder() throws {
        #expect(try EpicCascade().command(url: Self.url) == "/crow-cascade-epic \(Self.url)")
        #expect(try EpicCascade(flags: "  ").flags.isEmpty)
        let all = "--wave 2 --gate human --reviewer octo-cat --dry-run --explore --no-comment"
        #expect(try EpicCascade(flags: "\n" + all.replacing(" ", with: "  ")).command(url: Self.url)
            == "/crow-cascade-epic \(Self.url) \(all)")
    }

    @Test(arguments: [
        "--force", "now", "--gate", "--gate maybe", "--gate --dry-run", "--reviewer", "--reviewer @x;rm", "--wave 0",
        "--wave two", "--wave 1000", "--dry-run --dry-run", "--gate human --gate auto", "--gate=human",
    ])
    func anythingElseIsRefused(_ flags: String) {
        #expect(throws: EpicCascade.Invalid.self) { _ = try EpicCascade(flags: flags) }
    }

    @Test func aCascadesNamesIgnoreAPRsBranch() {
        let n = StartWork.names(
            repo: "Crow", ticketToken: "1802", slug: "one-dispatch", explore: false, cascade: true,
            prBranch: "feature/crow-1803-x", devRoot: "/d", workspace: "W")
        #expect(n.directory == "crow-1802-cascade-one-dispatch")
        #expect(n.branch == "feature/crow-1802-cascade-one-dispatch")
        #expect(n.worktreePath == "/d/W/crow-1802-cascade-one-dispatch")
    }
}
