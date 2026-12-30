import AppKit
import JavaScriptCore
import Testing
@testable import LongRunCodex

@MainActor
struct PrivateLoginTests {
    @Test func autofillRequiresAnOfficialLoopbackFlow() throws {
        let raw = "https://auth.openai.com/oauth/authorize?client_id=fixture&response_type=code&state=test" +
            "&code_challenge=example&code_challenge_method=S256&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback"
        #expect(PrivateLogin.accepts(try #require(URL(string: raw))))
        for invalid in [raw + "&redirect_uri=https://example.org", raw.replacing("1455", with: "1456"),
                        raw.replacing("localhost", with: "example.org"), raw.replacing("S256", with: "plain"),
                        raw.replacing("auth.openai.com", with: "auth.openai.com.example.org")] {
            #expect(!PrivateLogin.accepts(try #require(URL(string: invalid))))
        }
    }

    @Test func scriptsCompileWithoutOpeningBrowsers() throws {
        for browser in PrivateLogin.Browser.allCases {
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.rawValue) != nil else { continue }
            let script = try #require(NSAppleScript(source: browser.source))
            var error: NSDictionary?
            let compiled = script.compileAndReturnError(&error)
            #expect(compiled, "\(browser.title): \(String(describing: error))")
        }
    }

    @Test func onlySelectBrowsersWithAPrivateWindowCommand() {
        typealias Browser = PrivateLogin.Browser
        let supported = Set(Browser.allCases.map(\.rawValue))
        #expect(Browser.choose(preferred: Browser.safari.rawValue, installed: supported, accessible: false) == .chrome)
        #expect(Browser.choose(preferred: Browser.safari.rawValue, installed: supported, accessible: true) == .chrome)
        #expect(Browser.choose(preferred: Browser.edge.rawValue, installed: supported, accessible: true) == .edge)
        #expect(Browser.choose(preferred: nil, installed: [Browser.safari.rawValue], accessible: false) == nil)
        #expect(Browser.choose(preferred: nil, installed: [Browser.safari.rawValue], accessible: true) == .safari)
    }

    @Test func onlyExpectedFormsInTheSameOfficialSession() throws {
        let context = try #require(JSContext())
        context.evaluateScript("""
            const window = {}, top = window, location = {origin: 'https://auth.openai.com', pathname: '/log-in'};
            const sessionStorage = new class {
              setItem(k,v){this[k]=v} getItem(k){return this[k]} removeItem(k){delete this[k]}
            };
            let submits = 0;
            const button = { getClientRects:()=>[1], hasAttribute:()=>false, click:()=>submits++, disabled:false, innerText:'Continue' };
            const social = { getClientRects:()=>[1], hasAttribute:()=>false, click:()=>submits++, disabled:false, innerText:'Continue with Google' };
            const form = { method:'post', action:location.origin, querySelectorAll:()=>[button, social] };
            button.form = form;
            social.form = form;
            class URL { constructor(value) { this.origin = value } }
            class Event {}
            class HTMLInputElement {
              get value(){return this.data || ''} set value(v){this.data=v}
              getClientRects(){return [1]} dispatchEvent(){}
            }
            const input = new HTMLInputElement();
            input.form = form; input.type = 'email';
            const document = {body:{innerText:''}, querySelectorAll:s=>s==='input'?[input]:[]};
            const setInterval = (_fn, _ms) => 1;
            const clearInterval = (_id) => {};
            """)
        func run(_ step: PrivateLogin.Step, _ value: String? = nil) throws -> String {
            let script = try #require(PrivateLogin.formScript(step, value: value, email: "test@example.com", nonce: "session"))
            return try #require(context.evaluateScript(script)?.toString())
        }
        #expect(try run(.email) == "ready")
        #expect(try run(.email, "test@example.com") == "submitted")
        #expect(try run(.email) == "stop")
        context.evaluateScript("input.value=''; input.type='password'; location.pathname='/log-in/password';")
        #expect(try run(.password) != "ready")
        context.evaluateScript("document.body.innerText='other-test@example.com'")
        #expect(try run(.password) != "ready")
        context.evaluateScript("document.body.innerText='test@example.com'; form.action='https://example.org'")
        #expect(try run(.password) == "stop")
        context.evaluateScript("form.action=location.origin; location.origin='https://auth.openai.com.example.org'")
        #expect(try run(.password) == "stop")
        context.evaluateScript("location.origin=form.action; location.pathname='/consent'")
        #expect(try run(.password) == "stop")
        context.evaluateScript("location.pathname='/log-in/password'")
        #expect(try run(.password) == "ready")
        let unusual = "test \"quoted\" \\ ' + \n"
        #expect(try run(.password, unusual) == "submitted")
        #expect(context.evaluateScript("input.value")?.toString() == unusual)
        context.evaluateScript("input.value='';input.type='text';input.name='code';input.autocomplete='one-time-code';location.pathname='/mfa/email'")
        #expect(try run(.totp) != "ready")
        context.evaluateScript("location.pathname='/mfa-challenge/fixture';document.body.innerText='Check your authenticator app';button.disabled=true")
        #expect(try run(.totp, "012345") == "submitted")
        context.evaluateScript("input.value=''")
        #expect(try run(.totp) == "stop")
        #expect(context.evaluateScript("submits")?.toInt32() == 2)
        #expect(context.exception == nil)
    }
}
