import Foundation
import Testing
@testable import CrowCore

/// The pure rules behind noticing an AWS sign-in (crow#2014).
@Suite("AWSSignIn")
struct AWSSignInTests {
    @Test("Profile names: what aws takes, never an option or a quote")
    func profileNames() {
        for good in ["demo", "demo-prod", "Dev_1.eu@acme", "team/prod:read", "two words", String(repeating: "a", count: 128)] {
            #expect(AWSSignIn.profileName(" \(good)\n") == good)
        }
        for bad in ["", "  ", "--debug", "-x", "a`b", "a\"b", "a'b", "a\nb", "a;b", "$(x)", String(repeating: "a", count: 129)] {
            #expect(AWSSignIn.profileName(bad) == nil, "\(bad)")
        }
    }

    @Test("Account numbers: 12 digits, however grouped")
    func accounts() {
        #expect(AWSSignIn.accountNumber("111122223333") == "111122223333")
        #expect(AWSSignIn.accountNumber(" 1111-2222-3333 ") == "111122223333")
        for bad in ["", "11112222333", "1111222233334", "11112222333a", "١١١١٢٢٢٢٣٣٣٣"] {
            #expect(AWSSignIn.accountNumber(bad) == nil, "\(bad)")
        }
    }

    @Test("Steps: one line each, no empties or repeats, capped")
    func steps() throws {
        #expect(AWSSignIn.steps([" read\n the  logs ", "", "read the logs", "roll out"]) == ["read the logs", "roll out"])
        #expect(AWSSignIn.steps([]) == nil && AWSSignIn.steps([" ", "\n"]) == nil)
        #expect(AWSSignIn.steps((0...AWSSignIn.maxSteps).map { "step \($0)" }) == nil)
        let long = try #require(AWSSignIn.steps([String(repeating: "x", count: 500)])?.first)
        #expect(long.count == AWSSignIn.maxStepLength && long.hasSuffix("…"))
    }

    @Test("What an answer from the AWS CLI means")
    func answers() {
        func answer(_ code: Int32?, _ output: String, timedOut: Bool = false) -> AWSSignIn.Answer {
            AWSSignIn.answer(exitCode: code, timedOut: timedOut, output: output)
        }
        #expect(answer(0, "111122223333\n") == .signedIn(account: "111122223333"))
        #expect(answer(0, "a warning about python 3.8\n111122223333\n") == .signedIn(account: "111122223333"))
        #expect(answer(0, "None\n") == .failed)
        #expect(answer(nil, "") == .failed)
        #expect(answer(0, "111122223333", timedOut: true) == .noAnswer)
        #expect(answer(255, "The config profile (demo) could not be found") == .noProfile)
        #expect(answer(255, "Could not connect to the endpoint URL: \"https://sts.amazonaws.com/\"") == .noAnswer)
        for out in ["Error loading SSO Token: Token for demo does not exist",
                    "Error when retrieving token from sso: Token has expired and refresh failed",
                    "The SSO session associated with this profile has expired or is otherwise invalid.",
                    "Unable to locate credentials. You can configure credentials by running \"aws configure\".",
                    "An error occurred (InvalidClientTokenId) when calling the GetCallerIdentity operation"] {
            #expect(answer(255, out) == .signedOut, "\(out)")
        }
        #expect(answer(254, "An error occurred (AccessDenied)") == .failed)
        // The question itself keeps the ARN and the user id out of the answer.
        #expect(AWSSignIn.askArguments(profile: "demo").suffix(4) == ["--query", "Account", "--output", "text"])
    }

    @Test("A profile stands signed in only on the expected account")
    func standing() {
        typealias Standing = AWSSignIn.Standing
        #expect(Standing(answer: nil, expected: "111122223333") == .unknown)
        #expect(Standing(answer: .signedIn(account: "111122223333"), expected: "111122223333") == .signedIn)
        let other = Standing(answer: .signedIn(account: "444455556666"), expected: "111122223333")
        #expect(other == .otherAccount(found: "444455556666") && other.foundAccount == "444455556666")
        let said = other.message(profile: "demo", expected: "111122223333")
        #expect(said.contains("444455556666") && said.contains("111122223333"))
        #expect(Standing.noProfile.message(profile: "two words", expected: nil).contains("--profile \"two words\""))
    }

    @Test("The environment: no profile, keys, pager or prompt from the login shell")
    func environment() {
        let env = AWSSignIn.environment([
            "PATH": "/bin", "AWS_PROFILE": "x", "AWS_DEFAULT_PROFILE": "x", "AWS_ACCESS_KEY_ID": "FAKE",
            "AWS_SECRET_ACCESS_KEY": "FAKE", "AWS_SESSION_TOKEN": "FAKE", "AWS_CONFIG_FILE": "/c", "AWS_PAGER": "less",
        ])
        #expect(env == ["PATH": "/bin", "AWS_CONFIG_FILE": "/c", "AWS_PAGER": "", "AWS_CLI_AUTO_PROMPT": "off"])
    }

    @Test("Sign-in links: https on AWS's own hosts only")
    func links() {
        for good in ["https://device.sso.us-east-1.amazonaws.com/?user_code=WXYZ-TEST", "https://acme.awsapps.com/start/#/device",
                     "https://oidc.us-east-1.amazonaws.com/authorize?a=b", "https://ssoins-1.portal.us-east-1.app.aws/"] {
            #expect(AWSSignIn.signInURL("  \(good) ") == good)
        }
        for bad in ["http://device.sso.us-east-1.amazonaws.com/", "https://amazonaws.com.evil.test/", "https://evilamazonaws.com/",
                    "https://amazonaws.com@evil.test/", "https://u:p@acme.awsapps.com/", "javascript:alert(1)", "WXYZ-TEST", ""] {
            #expect(AWSSignIn.signInURL(bad) == nil, "\(bad)")
        }
    }

    @Test("The link and the code out of what aws sso login prints")
    func loginOutput() {
        var output = AWSSignIn.LoginOutput()
        for line in ["Browser will not be automatically opened.", "Please visit the following URL:", "",
                     "https://device.sso.us-east-1.amazonaws.com/", "", "Then enter the code:", ""] { output.read(line) }
        #expect(output.code == nil && !output.isComplete)
        output.read("WXYZ-TEST")
        #expect(output.best == "https://device.sso.us-east-1.amazonaws.com/" && output.code == "WXYZ-TEST")
        output.read("https://device.sso.us-east-1.amazonaws.com/?user_code=WXYZ-TEST")
        #expect(output.isComplete && output.best?.hasSuffix("user_code=WXYZ-TEST") == true)
        #expect(AWSSignIn.loginArguments(profile: "demo", mode: .browser) == ["sso", "login", "--profile", "demo"])
        #expect(AWSSignIn.loginArguments(profile: "demo", mode: .device).suffix(2) == ["--use-device-code", "--no-browser"])
    }

    @Test("Why a sign-in failed, never quoting what the CLI printed")
    func problems() {
        typealias Problem = AWSSignIn.LoginProblem
        let cases: [(String, Problem)] = [
            ("The config profile (demo) could not be found", .noProfile),
            ("Missing the following required SSO configuration values: sso_start_url … run: aws configure sso", .noSSO),
            ("The specified sso-session does not exist: \"x\"", .noSSO),
            ("Unknown options: --use-device-code", .oldCLI),
            ("Could not connect to the endpoint URL", .noAnswer),
            ("The pending authorization to retrieve an SSO token has expired.", .timedOut),
            ("SECRET-OUTPUT", .failed),
        ]
        for (output, problem) in cases {
            #expect(Problem(output: output) == problem, "\(output)")
            #expect(!Problem(output: output).message(profile: "demo").contains("SECRET"))
        }
    }

    @Test("The notice is one line that names every step")
    func notice() {
        let text = AWSSignIn.notice(profile: "demo", steps: ["read the logs", "roll out"])
        #expect(text.hasPrefix("[crow] AWS profile `demo`") && text.contains("read the logs; roll out"))
        #expect(text.filter { $0 == "\n" }.count == 1 && text.hasSuffix("\n"))
    }
}
