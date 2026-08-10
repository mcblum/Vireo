import XCTest
@testable import Vireo

/// Header forensics behind the abuse report (0.0.57).
///
/// The load-bearing test in this file is `test_forgedDKIM_isNeverVerified`: Vireo
/// does no DKIM cryptography, so a `DKIM-Signature: d=` is only ever the sender's
/// claim. If a forged one could reach `isVerified`, the app would aim complaints
/// at innocent third parties on the spammer's instruction.
final class SpamForensicsTests: XCTestCase {

    private func lines(_ raw: String) -> [(name: String, value: String)] {
        SpamForensics.headerLines(Data(raw.utf8))
    }

    // MARK: - Header reading

    func test_headerLines_keepsEveryOccurrenceInOrder() {
        let raw = """
        Received: from b.example.com; Sat, 2 Aug 2026 10:00:00 -0500
        Received: from a.example.com; Sat, 2 Aug 2026 09:59:00 -0500
        DKIM-Signature: v=1; d=sendgrid.net; s=s1
        DKIM-Signature: v=1; d=gutterbros.example; s=s2
        Subject: Gutters

        body
        """
        let got = lines(raw)
        XCTAssertEqual(got.filter { $0.name == "received" }.count, 2,
                       "a dictionary reader would collapse these to one")
        XCTAssertEqual(got.filter { $0.name == "dkim-signature" }.count, 2)
        XCTAssertTrue(got.first!.value.contains("b.example.com"),
                      "file order must be preserved — it encodes transit order")
    }

    func test_headerLines_unfoldsContinuations() {
        let got = lines("Authentication-Results: mx.example.com;\n\tdkim=pass header.d=x.com\n\nbody")
        XCTAssertEqual(got.count, 1)
        XCTAssertTrue(got[0].value.contains("dkim=pass header.d=x.com"))
    }

    func test_headerLines_stopsAtTheBody() {
        let got = lines("Subject: Hi\n\nX-Not-A-Header: this is body text\n")
        XCTAssertEqual(got.map(\.name), ["subject"])
    }

    // MARK: - The trust rule

    func test_forgedDKIM_isNeverVerified() {
        // A spammer claims to be Chase; our own MX says that signature failed and
        // only the spammer's own ESP domain passed.
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; dkim=pass header.d=sendgrid.net; \
        dkim=fail header.d=chase.com; spf=pass
        DKIM-Signature: v=1; d=chase.com; s=forged
        DKIM-Signature: v=1; d=sendgrid.net; s=s1
        From: "Chase" <alerts@chase.com>
        Return-Path: <bounce-99@em1234.gutterbros.example>

        body
        """))

        XCTAssertEqual(e.verifiedDKIMDomains, ["sendgrid.net"],
                       "only the dkim=pass clause's own header.d may be verified")
        XCTAssertFalse(e.verifiedDKIMDomains.contains("chase.com"),
                       "a FAILING signature must never be promoted to verified")

        let contacts = SpamForensics.abuseContacts(e, ownDomains: ["mattblum.com"])
        XCTAssertNil(contacts.first { $0.domain == "chase.com" },
                     "a spoofed non-provider domain is never a recipient — reporting "
                     + "to the domain a spammer merely NAMED is the abuse vector")
        XCTAssertEqual(contacts.map(\.address), ["abuse@sendgrid.com"],
                       "the verified signer routes to its provider's desk")
        XCTAssertTrue(contacts[0].isVerified)
    }

    func test_authResults_onlyTheFirstIsTrusted() {
        // The second A-R was written by an upstream the spammer controls; it
        // claims a pass for a domain our own MX never vouched for.
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; dkim=pass header.d=sendgrid.net
        Authentication-Results: evil.example; dkim=pass header.d=whitehouse.gov

        body
        """))
        XCTAssertEqual(e.verifiedDKIMDomains, ["sendgrid.net"])
        XCTAssertFalse(e.verifiedDKIMDomains.contains("whitehouse.gov"),
                       "headers are prepended in transit — only the FIRST A-R is our own MX's")
    }

    func test_authResults_semicolonInsideAComment_doesNotSplitTheClause() {
        // VERBATIM from Matt's Mail-in-a-Box (field find 2026-08-03). The `;` in
        // "(0-bit key; unprotected)" tore the clause in two under a naive
        // split(";"), so `dkim=fail` lost its header.d and the verdict vanished —
        // on essentially every message his own server stamped.
        let header = #"box.nationalmachine.net;"# + "\n\t"
            + #"dkim=fail reason="key not found in DNS" (0-bit key; unprotected) "#
            + #"header.d=ulmsyporg.onmicrosoft.com header.i=@ulmsyporg.onmicrosoft.com header.b="rGS5d4w9";"#
            + "\n\tdkim-atps=neutral"

        let got = SpamForensics.parseAuthenticationResults(header)
        XCTAssertEqual(got, [.init(method: "dkim", result: "fail",
                                   domain: "ulmsyporg.onmicrosoft.com")],
                       "the comment's semicolon must not separate clauses")
    }

    func test_authResultClauses_respectsQuotesAndNesting() {
        XCTAssertEqual(SpamForensics.authResultClauses(#"a; b="x;y"; c (p;q) d; e"#)
                        .map { $0.trimmingCharacters(in: .whitespaces) },
                       ["a", #"b="x;y""#, "c (p;q) d", "e"])
        XCTAssertEqual(SpamForensics.authResultClauses("only one").count, 1)
        XCTAssertTrue(SpamForensics.authResultClauses("").isEmpty)
        XCTAssertEqual(SpamForensics.authResultClauses("a;;;b").count, 2,
                       "empty clauses are dropped, not emitted")
    }

    func test_authservID_survivesACommentedID() {
        XCTAssertEqual(SpamForensics.authservID("mx.example (a; b); dkim=pass header.d=x.example"),
                       "mx.example")
    }

    func test_authResults_mergesTheMultiHEADERForm() {
        // Field find 2026-08-02 (Mail-in-a-Box / Postfix + OpenDKIM + OpenDMARC):
        // each method gets its OWN Authentication-Results header. Reading only
        // the first saw `dmarc=none` and missed the `dkim=fail` two lines down —
        // the exact signal the report exists to surface.
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: box.nationalmachine.net; dmarc=none (p=none dis=none) header.from=tenant.example
        Authentication-Results: box.nationalmachine.net; spf=pass smtp.mailfrom=bounce@tenant.example
        Authentication-Results: box.nationalmachine.net;\t\
        dkim=fail reason="key not found in DNS" (0-bit key) header.d=tenant.example header.b="rGS5"

        body
        """))
        XCTAssertEqual(e.failedDKIMDomains, ["tenant.example"],
                       "the dkim verdict lives in the THIRD header here")
        XCTAssertEqual(e.dmarcResult, "none")
        XCTAssertEqual(e.spfResult, "pass")
    }

    func test_authResults_trustStopsAtTheFirstForeignAuthservID() {
        // The contiguity rule. A spammer can pre-write a header CLAIMING our
        // authserv-id before sending — it then sits BELOW our MX's genuine
        // block (headers are prepended). Trusting "any header with our id"
        // would swallow it; trust must stop at the first foreign id.
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: box.nationalmachine.net; dmarc=none header.from=x.example
        Authentication-Results: evil.example; dkim=pass header.d=whitehouse.gov
        Authentication-Results: box.nationalmachine.net; dkim=pass header.d=forged-by-sender.example

        body
        """))
        XCTAssertTrue(e.verifiedDKIMDomains.isEmpty,
                      "a same-id header AFTER a foreign one can only be forged")
        XCTAssertFalse(e.verifiedDKIMDomains.contains("whitehouse.gov"),
                       "a foreign authserv-id is the spammer's own claim")
        XCTAssertEqual(e.dmarcResult, "none", "the genuine first header is still read")
    }

    func test_trustedAuthResults_takesTheContiguousPrefixRun() {
        let ours = "box.example.net; dkim=pass header.d=a.example"
        let ours2 = "box.example.net; spf=pass smtp.mailfrom=b@c.example"
        let foreign = "relay.example; dkim=pass header.d=x.example"
        XCTAssertEqual(SpamForensics.trustedAuthResults([ours, ours2, foreign, ours]),
                       [ours, ours2])
        XCTAssertEqual(SpamForensics.trustedAuthResults([ours]), [ours])
        XCTAssertTrue(SpamForensics.trustedAuthResults([]).isEmpty)
    }

    func test_authservID_stripsTheOptionalVersion() {
        XCTAssertEqual(SpamForensics.authservID("box.example.net 1; dkim=pass"), "box.example.net")
        XCTAssertEqual(SpamForensics.authservID("  Box.Example.NET ; spf=pass"), "box.example.net")
        XCTAssertNil(SpamForensics.authservID(""))
    }

    func test_organizationDomain_keepsMicrosoftTenants() {
        // onmicrosoft.com is a public suffix; the tenant IS the organization, and
        // it's the only part that says WHICH tenant to complain about.
        XCTAssertEqual(SpamForensics.organizationDomain("xulmsyporg.onmicrosoft.com"),
                       "xulmsyporg.onmicrosoft.com")
    }

    func test_parseAuthResults_readsEveryMethodIndependently() {
        let got = SpamForensics.parseAuthenticationResults(
            "mx.example; spf=pass smtp.mailfrom=spf.example; "
            + "dkim=pass header.d=real.example; dmarc=fail header.from=dmarc.example")
        XCTAssertEqual(got, [
            .init(method: "spf", result: "pass", domain: "spf.example"),
            .init(method: "dkim", result: "pass", domain: "real.example"),
            .init(method: "dmarc", result: "fail", domain: nil),
        ], "DKIM names its signer, SPF the envelope domain it checked; "
           + "DMARC's header.from is freely forgeable and contributes none")
    }

    func test_parseAuthResults_toleratesCommentaryAndCase() {
        let got = SpamForensics.parseAuthenticationResults(
            "mx.example; DKIM=Pass (1024-bit key) header.d=Real.Example")
        XCTAssertEqual(got, [.init(method: "dkim", result: "pass", domain: "real.example")])
    }

    func test_parseAuthResults_skipsTheAuthservIDAndUnknownMethods() {
        let got = SpamForensics.parseAuthenticationResults(
            "mx.example.com; iprev=pass; x-vendor-check=whatever; dkim=pass header.d=a.example")
        XCTAssertEqual(got.map(\.method), ["dkim"],
                       "an unknown method's vocabulary is unknown — guessing is how a pass gets invented")
    }

    // MARK: - The reachability policy (verified-or-provider, else nothing)

    func test_spoofedEverything_yieldsNoContacts() {
        // The grey-out case (owner ruling 2026-08-03): every claim is spoofed
        // and none maps to a provider — offering a report that reaches no one
        // teaches the user the button does nothing.
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; dkim=fail header.d=chase.com
        DKIM-Signature: v=1; d=chase.com; s=forged
        From: "Chase" <alerts@chase.com>
        Return-Path: <bounce@random-throwaway.example>

        body
        """))
        XCTAssertEqual(e.failedDKIMDomains, ["chase.com"])
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: []).isEmpty,
                      "spoofed + unmapped = nothing worth sending; the verb greys")
    }

    func test_disposableTenant_routesToItsProvider() {
        // The Zip Homes shape (field message 2026-08-02, verbatim structure):
        // the tenant's DKIM key is already deleted (dkim=fail), but SPF still
        // passes on the sibling tenant — and BOTH live under Microsoft, whose
        // desk can kill them. This is what the provider directory is for.
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: box.nationalmachine.net; dmarc=none (p=none dis=none) header.from=xulmsyporg.onmicrosoft.com
        Authentication-Results: box.nationalmachine.net; spf=pass smtp.mailfrom=bounce@xulmsyporg.onmicrosoft.com
        Authentication-Results: box.nationalmachine.net; dkim=fail reason="key not found in DNS" (0-bit key; unprotected) header.d=ulmsyporg.onmicrosoft.com
        Return-Path: <bounce@xulmsyporg.onmicrosoft.com>
        From: Zip Homes <sales@xulmsyporg.onmicrosoft.com>

        body
        """))
        XCTAssertEqual(e.spfResult, "pass")
        XCTAssertEqual(e.spfDomain, "xulmsyporg.onmicrosoft.com",
                       "the tenant label survives org-reduction (onmicrosoft.com is a public suffix)")

        let contacts = SpamForensics.abuseContacts(e, ownDomains: ["nationalmachine.net"])
        XCTAssertEqual(contacts.map(\.address), ["abuse@messaging.microsoft.com"],
                       "two throwaway tenants collapse to ONE row for the parent")
        XCTAssertEqual(contacts[0].trust, .verified, "SPF pass is our MX's own statement")
        XCTAssertTrue(contacts[0].reason.contains("Microsoft"), contacts[0].reason)
    }

    func test_spfPass_verifiesTheEnvelopeDomain() {
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; spf=pass smtp.mailfrom=bounce@mail.gutterco.example

        body
        """))
        XCTAssertEqual(e.verifiedDomains, ["gutterco.example"])
        let contacts = SpamForensics.abuseContacts(e, ownDomains: [])
        XCTAssertEqual(contacts.map(\.address), ["abuse@gutterco.example"],
                       "a verified non-provider domain gets RFC 2142 abuse@ directly")
        XCTAssertEqual(contacts[0].trust, .verified)
    }

    func test_spfFail_verifiesNothing() {
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; spf=softfail smtp.mailfrom=bounce@fake.example

        body
        """))
        XCTAssertTrue(e.verifiedDomains.isEmpty, "only spf=pass is evidence")
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: []).isEmpty)
    }

    func test_claimedProviderDomain_isOfferedUnchecked() {
        // The claim is sender-written, but the CLAIMED host is a provider who
        // can verify it themselves — offered, never pre-selected.
        let e = SpamForensics.evidence(headerLines: lines("""
        DKIM-Signature: v=1; d=x.mcsv.net; s=k1

        body
        """))
        let contacts = SpamForensics.abuseContacts(e, ownDomains: [])
        XCTAssertEqual(contacts.map(\.address), ["abuse@mailchimp.com"])
        XCTAssertEqual(contacts[0].trust, .unverified)
        XCTAssertFalse(contacts[0].trust.isPreselected)
    }

    func test_unverifiedUnmappedClaims_areNeverContacts() {
        let e = SpamForensics.evidence(headerLines: lines("""
        DKIM-Signature: v=1; d=randomcorp.example; s=k1
        Return-Path: <b@another-random.example>

        body
        """))
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: []).isEmpty,
                      "sender-written claims that verify nothing and map to no provider are noise")
    }

    func test_providerDirectory_lookups() {
        XCTAssertEqual(ProviderDirectory.provider(for: "xulmsyporg.onmicrosoft.com")?.name,
                       "Microsoft 365")
        XCTAssertEqual(ProviderDirectory.provider(for: "sendgrid.net")?.abuseAddress,
                       "abuse@sendgrid.com")
        XCTAssertEqual(ProviderDirectory.provider(for: "em1.sendgrid.net")?.name, "SendGrid",
                       "suffix match covers sending subdomains")
        XCTAssertNil(ProviderDirectory.provider(for: "gutterbros.example"))
        XCTAssertNil(ProviderDirectory.provider(for: "notsendgrid.net"),
                     "suffix match must respect label boundaries")
    }

    func test_passBeatsFailForTheSameDomain() {
        // A sender legitimately signing with two keys, one mangled in transit,
        // is authentic — not contradicted.
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; dkim=pass header.d=shop.example; \
        dkim=fail header.d=shop.example

        body
        """))
        XCTAssertEqual(e.verifiedDKIMDomains, ["shop.example"])
        XCTAssertTrue(e.failedDKIMDomains.isEmpty, "a domain must not hold two trust levels")
        XCTAssertEqual(SpamForensics.abuseContacts(e, ownDomains: []).first?.trust, .verified)
    }

    func test_dmarcFail_isDistinguishedFromDmarcNone() {
        // `none` means the domain publishes no policy — silence, not a failure.
        // Treating it as one would cry forgery on a large share of ordinary mail.
        let failed = SpamForensics.evidence(headerLines: lines(
            "Authentication-Results: mx.mattblum.com; dmarc=fail header.from=chase.com\n\nbody"))
        XCTAssertEqual(failed.dmarcResult, "fail")
        XCTAssertTrue(failed.dmarcFailed)

        let none = SpamForensics.evidence(headerLines: lines(
            "Authentication-Results: mx.mattblum.com; dmarc=none header.from=small.example\n\nbody"))
        XCTAssertEqual(none.dmarcResult, "none")
        XCTAssertFalse(none.dmarcFailed, "no published policy is not an accusation")

        let silent = SpamForensics.evidence(headerLines: lines("Subject: x\n\nbody"))
        XCTAssertNil(silent.dmarcResult)
        XCTAssertFalse(silent.dmarcFailed)
    }

    func test_dmarcDomainNeverBecomesAContact() {
        // header.from on a DMARC clause is the FROM domain, not a signer.
        let e = SpamForensics.evidence(headerLines: lines(
            "Authentication-Results: mx.mattblum.com; dmarc=pass header.from=chase.com\n\nbody"))
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: []).isEmpty,
                      "DMARC names no signer — only DKIM does")
    }

    func test_spfVerdictIsCaptured() {
        let e = SpamForensics.evidence(headerLines: lines(
            "Authentication-Results: mx.mattblum.com; spf=softfail smtp.mailfrom=x.example\n\nbody"))
        XCTAssertEqual(e.spfResult, "softfail")
        XCTAssertEqual(e.spfDomain, "x.example", "bare-domain smtp.mailfrom form")
    }

    // MARK: - Tag parsing

    func test_tagValue_matchesOnTagBoundaries() {
        let sig = "v=1; a=rsa-sha256; d=sendgrid.net; s=s1; bh=abc; h=from:to"
        XCTAssertEqual(SpamForensics.tagValue("d", in: sig), "sendgrid.net")
        XCTAssertEqual(SpamForensics.tagValue("s", in: sig), "s1")
    }

    func test_tagValue_doesNotMatchASuffixOfAnotherTag() {
        // The bug this guards: `d=` naively found inside `header.d=`, or `h=`
        // found inside `bh=`, silently mis-attributing the signer.
        XCTAssertEqual(SpamForensics.tagValue("d", in: "dkim=pass header.d=real.example"),
                       nil, "there is no standalone d= tag here")
        XCTAssertEqual(SpamForensics.tagValue("h", in: "bh=notthis; h=from:to"), "from:to")
    }

    // MARK: - Organization domain

    func test_organizationDomain_reducesSendingSubdomains() {
        XCTAssertEqual(SpamForensics.organizationDomain("em1234.marketing.example.com"), "example.com")
        XCTAssertEqual(SpamForensics.organizationDomain("example.com"), "example.com")
        XCTAssertEqual(SpamForensics.organizationDomain("EXAMPLE.COM"), "example.com")
    }

    func test_organizationDomain_widensForMultiPartSuffixes() {
        XCTAssertEqual(SpamForensics.organizationDomain("mail.gutters.co.uk"), "gutters.co.uk",
                       "reducing to co.uk would aim the report at the registry")
        XCTAssertEqual(SpamForensics.organizationDomain("news.shop.com.au"), "shop.com.au")
    }

    // MARK: - Contacts

    func test_ownDomainsAreExcluded() {
        // A forwarder rewrites Return-Path to the user's own domain; a report
        // aimed there is a complaint about themselves.
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; dkim=pass header.d=mattblum.com
        Return-Path: <bounce@mattblum.com>

        body
        """))
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: ["mattblum.com"]).isEmpty)
    }

    func test_fromDomainAloneIsNeverAContact() {
        // From: is the most trivially forged field; complaining to the domain a
        // spammer impersonated is worse than not complaining.
        let e = SpamForensics.evidence(headerLines: lines("From: <ceo@whitehouse.gov>\n\nbody"))
        XCTAssertEqual(e.fromDomain, "whitehouse.gov")
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: []).isEmpty)
    }

    func test_contactsAreDedupedAcrossSources() {
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; dkim=pass header.d=sendgrid.net
        DKIM-Signature: v=1; d=sendgrid.net; s=s1
        Return-Path: <bounce@sendgrid.net>

        body
        """))
        let contacts = SpamForensics.abuseContacts(e, ownDomains: [])
        XCTAssertEqual(contacts.map(\.address), ["abuse@sendgrid.com"],
                       "one resolved desk, one contact")
        XCTAssertTrue(contacts[0].isVerified, "the strongest provenance wins")
    }

    func test_nullReturnPath_yieldsNoContact() {
        let e = SpamForensics.evidence(headerLines: lines("Return-Path: <>\n\nbody"))
        XCTAssertNil(e.returnPathDomain)
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: []).isEmpty)
    }

    // MARK: - Evidence assembly

    func test_arrivalDate_prefersTheNewestReceived() {
        let e = SpamForensics.evidence(headerLines: lines("""
        Received: from b.example; Sat, 2 Aug 2026 10:00:00 -0500
        Received: from a.example; Sat, 2 Aug 2026 09:00:00 -0500
        Date: Fri, 1 Aug 2026 00:00:00 -0500

        body
        """))
        XCTAssertEqual(e.arrivalDate, "Sat, 2 Aug 2026 10:00:00 -0500")
    }

    func test_arrivalDate_fallsBackToDateHeader() {
        let e = SpamForensics.evidence(headerLines: lines("Date: Fri, 1 Aug 2026 00:00:00 -0500\n\nbody"))
        XCTAssertEqual(e.arrivalDate, "Fri, 1 Aug 2026 00:00:00 -0500")
    }

    func test_reportedDomain_prefersVerified() {
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; dkim=pass header.d=sendgrid.net
        Return-Path: <b@gutterbros.example>
        From: <sales@gutterbros.example>

        body
        """))
        XCTAssertEqual(e.reportedDomain, "sendgrid.net")
    }

    func test_espName_fromSigningDomain() {
        let e = SpamForensics.evidence(headerLines: lines("""
        Authentication-Results: mx.mattblum.com; dkim=pass header.d=em1234.sendgrid.net

        body
        """))
        XCTAssertEqual(e.espName, "SendGrid")
    }

    func test_espName_fromVendorHeaderPrefix() {
        let e = SpamForensics.evidence(headerLines: lines("X-CIO-Campaign-Id: 44\n\nbody"))
        XCTAssertEqual(e.espName, "Customer.io")
    }

    func test_espName_nilForOrdinaryMail() {
        let e = SpamForensics.evidence(headerLines: lines("From: <a@b.example>\n\nbody"))
        XCTAssertNil(e.espName)
    }

    func test_missingHeaders_degradeInsteadOfFailing() {
        // Spam is malformed by nature; nothing here may crash or block a report.
        let e = SpamForensics.evidence(headerLines: lines("Subject: only this\n\nbody"))
        XCTAssertEqual(e.subject, "only this")
        XCTAssertNil(e.reportedDomain)
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: []).isEmpty)
    }

    func test_emptyInput_isSafe() {
        XCTAssertTrue(SpamForensics.headerLines(Data()).isEmpty)
        let e = SpamForensics.evidence(headerLines: [])
        XCTAssertNil(e.fromAddress)
        XCTAssertTrue(SpamForensics.abuseContacts(e, ownDomains: []).isEmpty)
    }
}
