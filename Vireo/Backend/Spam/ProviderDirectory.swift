import Foundation

/// The curated map from sending-infrastructure domains to the party whose
/// abuse desk can actually act on a report (owner-approved 2026-08-03).
///
/// Why it exists: the domain a spam message *names* is very often not the
/// party who can stop it. A throwaway Microsoft 365 tenant
/// (`xulmsyporg.onmicrosoft.com`) is already abandoned by the time anyone
/// reports it — `abuse@` the tenant bounces, while Microsoft's desk can kill
/// the tenant AND its siblings. Same shape for every ESP: the customer is
/// disposable, the platform is not. This table routes the report to the
/// platform.
///
/// Curation policy — deliberately small and boring:
///   - Entries are added for providers with a STAFFED abuse desk that
///     documents (or conventionally staffs, RFC 2142) the listed address.
///   - The failure mode of a wrong entry is mild and visible: the report
///     sheet shows the exact address before anything sends, and a dead
///     address bounces back to the user.
///   - This is static bundled data — no lookups, no egress
///     (SECURITY.md row 13's "no lookup traffic" claim depends on that).
///
/// `SpamForensics.espName` reads display names from this same table, so the
/// provider the sheet NAMES and the desk the report GOES TO can never drift.
enum ProviderDirectory {

    struct Provider: Equatable {
        let name: String
        let abuseAddress: String
    }

    /// The provider hosting `domain`, if it is (or sits under) a known
    /// sending-infrastructure domain. `domain` is expected in the org-reduced
    /// form `SpamForensics.organizationDomain` yields — which preserves the
    /// tenant label for multi-part suffixes like `onmicrosoft.com`, so
    /// suffix-matching here still resolves the parent.
    static func provider(for domain: String) -> Provider? {
        let d = domain.lowercased()
        return entries.first { d == $0.suffix || d.hasSuffix("." + $0.suffix) }?.provider
    }

    // MARK: - The table

    private struct Entry {
        let suffix: String
        let provider: Provider
    }

    private static let entries: [Entry] = {
        func group(_ name: String, _ abuse: String, _ suffixes: [String]) -> [Entry] {
            suffixes.map { Entry(suffix: $0, provider: Provider(name: name, abuseAddress: abuse)) }
        }
        return
            // Hosted-mailbox platforms whose tenants/accounts are the spam vector.
            group("Microsoft 365", "abuse@messaging.microsoft.com",
                  ["onmicrosoft.com", "protection.outlook.com"])
            + group("Microsoft (Outlook.com)", "abuse@outlook.com",
                    ["outlook.com", "hotmail.com", "live.com", "msn.com"])
            // gappssmtp.com is Google Workspace's DKIM signing domain — the
            // single most common verified signer in the 2026-08-03 field scan
            // of Matt's spam folders (30/1200 messages).
            + group("Google (Gmail)", "abuse@gmail.com",
                    ["gmail.com", "googlemail.com", "gappssmtp.com"])
            + group("Yahoo", "abuse@yahoo.com", ["yahoo.com", "aol.com", "yahooinc.com"])
            + group("Apple (iCloud)", "abuse@icloud.com", ["icloud.com", "me.com", "mac.com"])
            + group("Zoho", "abuse@zohocorp.com", ["zoho.com", "zohomail.com"])
            // Bulk-sending platforms (ESPs) — the gutter-lead-gen tier.
            + group("SendGrid", "abuse@sendgrid.com", ["sendgrid.net", "sendgrid.com"])
            + group("Mailchimp", "abuse@mailchimp.com",
                    ["mailchimp.com", "mcsv.net", "rsgsv.net", "mandrillapp.com"])
            + group("Mailgun", "abuse@mailgun.com", ["mailgun.org", "mailgun.net", "mailgun.com"])
            + group("Amazon SES", "abuse@amazonaws.com", ["amazonses.com", "amazonaws.com"])
            + group("Postmark", "abuse@postmarkapp.com", ["postmarkapp.com"])
            + group("SparkPost", "abuse@sparkpost.com", ["sparkpostmail.com", "sparkpost.com"])
            + group("Mailjet", "abuse@mailjet.com", ["mailjet.com"])
            + group("Brevo", "abuse@sendinblue.com", ["sendinblue.com", "brevo.com"])
            + group("Customer.io", "abuse@customer.io", ["customeriomail.com", "customer.io"])
            + group("HubSpot", "abuse@hubspot.com", ["hubspotemail.net", "hubspot.com"])
            + group("Campaign Monitor", "abuse@campaignmonitor.com",
                    ["createsend.com", "cmail19.com", "cmail20.com"])
            + group("Constant Contact", "abuse@constantcontact.com",
                    ["ctctemail.com", "constantcontact.com"])
            + group("Klaviyo", "abuse@klaviyo.com", ["klaviyomail.com", "klaviyo.com"])
            + group("Salesforce Marketing Cloud", "abuse@salesforce.com",
                    ["exacttarget.com", "salesforce.com"])
            + group("ActiveCampaign", "abuse@activecampaign.com", ["activecampaign.com"])
            + group("AWeber", "abuse@aweber.com", ["aweber.com"])
            + group("MailerLite", "abuse@mailerlite.com", ["mailerlite.com"])
            + group("Braze", "abuse@braze.com", ["braze.com"])
            + group("Iterable", "abuse@iterable.com", ["iterable.com"])
            + group("Omnisend", "abuse@omnisend.com", ["omnisend.com"])
            + group("iContact", "abuse@icontact.com", ["icontact.com"])
            // Hosting whose customers send direct-to-MX.
            + group("GoDaddy", "abuse@godaddy.com", ["secureserver.net", "godaddy.com"])
            + group("OVH", "abuse@ovh.net", ["ovh.net", "ovh.com"])
    }()
}
