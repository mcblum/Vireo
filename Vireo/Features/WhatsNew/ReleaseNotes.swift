import Foundation

/// One released version's user-facing notes. `version` must match the app's
/// `CFBundleShortVersionString` (MARKETING_VERSION in project.yml) so the What's
/// New gate can tell which release the running build corresponds to.
struct ReleaseNote: Identifiable {
    let version: String
    let date: String          // human label, e.g. "June 2026"
    let headline: String
    let changes: [String]
    var repositoryURL: URL? = nil
    var id: String { version }
}

/// The single source of truth for in-app release notes. Newest first.
///
/// When cutting a release: bump MARKETING_VERSION in project.yml, then add a new
/// entry at the top here with the matching `version`. The What's New window shows
/// the entry whose `version` equals the running build, and surfaces it once per
/// version on launch (see RootView's What's New gate).
enum ReleaseNotes {
    static let all: [ReleaseNote] = [
        ReleaseNote(
            version: "0.0.92",
            date: "December 2026",
            headline: "Mail keeps arriving after your Mac sleeps",
            changes: [
                "Vireo could stop checking for mail after your Mac had been asleep, and not start again until you quit and reopened it. It now gives up on a mail server that has gone quiet and carries on.",
                "If checking for mail ever does get stuck, the bar at the bottom of the list now says so instead of looking fine.",
                "\u{201C}Last synced\u{201D} at the bottom of the list is up to date the moment you come back to Vireo. It could still show the time from when you last looked.",
                "Sending no longer waits forever on a mail server that stops answering. If the server takes your message but never confirms it, Vireo tells you it may already have been sent, so you don\u{2019}t send it twice by mistake.",
            ]),
        ReleaseNote(
            version: "0.0.91",
            date: "December 2026",
            headline: "Vireo is now open source!",
            changes: [],
            repositoryURL: URL(string: "https://github.com/mcblum/Vireo")),
        ReleaseNote(
            version: "0.0.90",
            date: "December 2026",
            headline: "No more sending the same email twice",
            changes: [
                "Clicking again right after Send no longer sends your message twice. While the composer slides away it ignores clicks, and a message that is already sending can't be sent a second time.",
                "Opening a draft that is still sending no longer gives you a copy to edit that won't be sent. Vireo tells you to click Undo if you want to change it.",
            ]),
        ReleaseNote(
            version: "0.0.89",
            date: "November 2026",
            headline: "An emoji picker, and junk mail that stays junked",
            changes: [
                "Type /emoji in a message to open an emoji picker. Search by name, move with the arrow keys, and press Return to insert. The ones you use most are listed first.",
                "Mail you mark as junk on your phone or another mail app now stays junked. Vireo used to move it back to your Inbox.",
                "A message with no date no longer goes missing from the list while still counting as unread. It is listed by when it arrived.",
            ]),
        ReleaseNote(
            version: "0.0.88",
            date: "November 2026",
            headline: "Bug fixes",
            changes: [
                "Bug fixes",
            ]),
        ReleaseNote(
            version: "0.0.87",
            date: "October 2026",
            headline: "No more pausing after a sync, and a list that redraws only what changed",
            changes: [
                "Vireo no longer pauses for a moment after each sync. New mail lands without the window catching its breath, and updating your contacts happens in the background.",
                "Deleting, archiving or reading mail no longer makes the message list hitch. Vireo redraws only the rows that changed instead of the whole list.",
                "Vireo opens faster. Mail sync, instant-mail connections and contacts start after your inbox is on screen, not while it is being drawn.",
                "A message you move out of your Inbox stays out, even when another copy of it arrives in the Inbox a few moments later.",
                "AI summaries saved before the last update get the same check new ones do. Any that state something the email doesn\u{2019}t say are removed, and the message shows its own first lines until you open it and Vireo writes a fresh one.",
                "Order emails the assistant couldn\u{2019}t read before, and wrongly marked as suspicious, are looked at again once. The spam flag comes off the ones that are fine.",
                "AI summaries no longer borrow wording from Vireo\u{2019}s own instructions when an email has little to say.",
                "Paste without Formatting (\u{21e7}\u{2318}V) and Remove Formatting (\u{2318}\\) in the Edit menu now also work in the signature and template editors in Settings.",
                "A workflow no longer runs a second time on a message it already handled when that message\u{2019}s tags change later.",
                "If a second copy of Vireo is opened by mistake, it quits straight away without starting anything, so it can\u{2019}t get in the way of the copy that\u{2019}s already running.",
                "If you send crash reports, Vireo no longer counts the time your Mac was asleep as a freeze, and its reports now say what Vireo was busy with when it got stuck, so slowdowns get fixed faster.",
            ]),
        ReleaseNote(
            version: "0.0.86",
            date: "October 2026",
            headline: "Find people by name, and an unread count on the Dock",
            changes: [
                "Typing someone\u{2019}s name in To finds them. The people you write to most come first, and contacts keep their real names instead of turning into bare addresses.",
                "Vireo\u{2019}s Dock icon shows how many unread conversations are waiting in your inboxes. Turn it off in Settings \u{25b8} Notifications.",
                "New mail appears in the list as soon as the sidebar counts it, instead of up to 20 seconds later.",
                "While writing, right-click for Paste without Formatting (\u{21e7}\u{2318}V) and Remove Formatting (\u{2318}\\), which turns the selected text back into plain text. Both are in the Edit menu too.",
                "AI summaries only say what the email says. A receipt shows its real total, an email with nothing in it gets no summary instead of a made-up one, and order emails Vireo couldn\u{2019}t read before are read properly.",
                "On Gmail, moving a message to a folder (by hand or with a workflow) always takes it out of your Inbox.",
                "Mail sent from a non-Gmail account is saved once in Sent, not twice.",
                "Replying from an open conversation no longer makes it disappear from the list.",
                "Each message shows who was copied, not just who it was to: \u{201C}to Luan \u{00b7} cc Aaron + 17\u{201D}.",
                "The contact card shows how many messages you\u{2019}ve really exchanged with someone, and when the last one was.",
                "The reader\u{2019}s buttons line up with the list\u{2019}s controls, and its menus say simply \u{201C}Archive\u{201D}, \u{201C}Move to Folder\u{201D} and so on.",
            ]),
        ReleaseNote(
            version: "0.0.85",
            date: "October 2026",
            headline: "Replies rise to the top, and a calmer window",
            changes: [
                "A conversation you reply to moves to the top of All Accounts \u{25b8} Inbox, the way it always did in a single account\u{2019}s inbox. A thread that changes date while you watch now moves straight away instead of waiting for the next reload.",
                "A reply to mail you sent is never hidden in Spam. If your mail server flags it, Vireo moves it back to the inbox with a \u{201C}Server: spam?\u{201D} marker, so you can confirm it or dismiss the warning.",
                "Designed emails show exactly as they were sent in Original view \u{2014} full width, their own colours and layout. Personal mail opens in Reader by default; flip either one and Vireo remembers that sender.",
                "Opening a conversation shows the whole thing. Clicking a message under an expanded thread jumps to it in place, and long threads show their newest three with \u{201C}Show all\u{201D} for the rest.",
                "Previews show what each person actually wrote, not the quoted reply underneath, and messages in a thread no longer repeat its subject.",
                "Unread mail is bold with a dot; read mail is regular. Conversations sit a little closer together, so more fit on screen.",
                "The sidebar marks where you are by dimming everything else, with no coloured blocks. Bold still means unread.",
                "One row of controls above the list: search, View, sync and compose, all the same height. View holds the filters and sort, and the chip names any filter that\u{2019}s on. Sync Now is \u{21e7}\u{2318}N. \u{201C}Threads\u{201D} is now \u{201C}Multiple-message threads\u{201D}.",
            ]),
        ReleaseNote(
            version: "0.0.84",
            date: "October 2026",
            headline: "Move people between To, Cc and Bcc",
            changes: [
                "Drag a recipient from one row to another \u{2014} To, Cc or Bcc. A hidden Cc or Bcc row opens while you drag. Right-click a recipient for Move to To, Cc or Bcc.",
                "Start typing the name of someone already on the message and they\u{2019}re suggested first, marked with the row they\u{2019}re in. Picking them moves them to the row you\u{2019}re typing in.",
                "Emails that don\u{2019}t choose a font show in the system font in Original view instead of Times, at a comfortable reading width.",
            ]),
        ReleaseNote(
            version: "0.0.83",
            date: "September 2026",
            headline: "Bug fixes",
            changes: [
                "Bug fixes",
            ]),
        ReleaseNote(
            version: "0.0.82",
            date: "September 2026",
            headline: "Mail you read somewhere else stops being bold here",
            changes: [
                "A message you read on your phone goes read in Vireo now, instead of sitting there bold with the unread count still counting it \u{2014} sometimes for half an hour, until something unrelated happened to shake the list. Vireo had always been told promptly: your phone marks it read, the server records it, and Vireo picks that up within about a minute and files it correctly. What it didn\u{2019}t do was redraw. A message being marked read is the one kind of change that adds nothing and removes nothing, and the part of Vireo that decides whether the screen is worth updating read that as nothing having happened at all. Reading on your phone, on the web, or in another mail app now all clear the bold and the badge on the next sync, without you touching anything.",
            ]),
        ReleaseNote(
            version: "0.0.81",
            date: "September 2026",
            headline: "Send a designed email \u{2014} and a composer that stops surprising you",
            changes: [
                "You can write an email in HTML now. The code button above the message (or Message \u{25b8} Edit as HTML) turns what you are writing into markup, with the code on one side and the real, rendered result on the other, updating as you type \u{2014} so a message with a proper header, a button, a coloured panel, the kind of thing a company newsletter looks like, is finally something you can send from Vireo. What you see in that preview is what your recipient gets: it is rendered exactly the way Vireo shows you mail from anyone else, nothing stripped or restyled. Images that live on someone else\u{2019}s server stay unloaded until you press Load Images, the same as everywhere else in Vireo. Going back to the ordinary editor keeps your text, but anything the ordinary editor can\u{2019}t express \u{2014} tables, colours, custom spacing \u{2014} won\u{2019}t survive the trip, and it says so before you do it.",
                "Designed emails can be saved as templates. Settings \u{25b8} Templates \u{25b8} the + button now offers New HTML Template beside the ordinary kind, with the same side-by-side editing and a styled starter document to work from. Inserting one lays the whole design into your draft rather than dropping a snippet at the cursor, and still fills in the subject and recipients you gave it \u{2014} only where those fields are still empty, as before.",
                "Typing a space after a link ends the link. It used to keep going: link a web address, carry on typing, and the rest of the sentence was quietly part of the link \u{2014} underlined on screen and genuinely clickable in the message that went out. The space now closes it, while a space typed inside a link you already made leaves that link alone.",
                "Save + Close waits until there is something to save. On a brand-new empty message it is greyed out \u{2014} pressing it used to make the whole composer vanish, which looks like losing something rather than never having had it. Discard beside it (or Esc) still closes an empty one.",
                "The button that closes a draft says what it does. It reads Save + Close now instead of just Close, and a draft you opened in its own window finally has one at all \u{2014} that window offered nothing but the red close button, which is a nerve-wracking thing to press when you are not sure your writing is safe. It always was saved; now the button says so.",
                "Vireo can find people it has never seen in your mail. Autocomplete used to offer only addresses harvested from messages you had already exchanged \u{2014} which is the wrong end of the problem when you are writing to someone for the first time. Settings \u{25b8} Contacts now has two answers: turn on access to your Mac\u{2019}s address book and everyone in it is offered too, and add people yourself for anyone who is in neither. Both show up everywhere a contact can \u{2014} the To field, mailing lists. Reading your address book is local and read-only; nothing is sent anywhere, and nothing is written back to it unless you use \u{201C}Add to Contacts\u{201D} on a contact card.",
                "When the same person is known more than one way, you see them once. Someone in your address book who also writes to you is a single row that keeps the real name from your address book and the position in the list their correspondence earns \u{2014} and a name you typed in yourself wins over both, since it is the one you chose on purpose.",
                "You can add anyone to a mailing list by typing their name and email \u{2014} \u{201C}Jane Doe jane@example.com\u{201D} \u{2014} which the field now understands. It only recognised an address on its own before, or a name wrapped in angle brackets, so adding someone you have never exchanged mail with meant knowing a syntax nobody tells you about. The suggestions underneath still only know people from your mail; they are a shortcut, not the only way in.",
                "A mailing list's people can be edited. Click anyone on the list \u{2014} or use the pencil beside them \u{2014} and their name and address load into the boxes above for correcting, keeping their place in the list. A typo'd address had no way back before this short of removing the person and adding them again. The boxes are now a name and an email, side by side, rather than one box that only ever asked for an address.",
                "Adding someone who is already on a list says so. It used to look like it had worked \u{2014} the text vanished, nothing appeared, and on a long list the row they were already on was nowhere in sight. Now it tells you, and leaves what you typed alone so you can correct it.",
                "The toolbar stops resizing when you open a message to write. The strip along the top of the window shrank by a few points the moment a draft appeared, nudging everything under it \u{2014} a leftover from the fix in the last version. It now stays exactly where it is.",
            ]),
        ReleaseNote(
            version: "0.0.80",
            date: "September 2026",
            headline: "Writing a reply behaves itself again",
            changes: [
                "Reply and Forward stopped borrowing the top of the window. The bar at the top of the reply panel \u{2014} the button that hides the original message, the pop-out, Close \u{2014} sat in the same strip as the window\u{2019}s own toolbar, so Refresh and New Message floated on top of it and, worse, swallowed the clicks meant for it. Hiding the original message did nothing at all, however many times you pressed it. The panel now starts below that strip and the toolbar steps aside while you are writing, so those buttons are yours again.",
                "The \u{201C}/\u{201D} menu stays where it belongs. In a reply long enough to scroll, it could leap out of the writing area and land on top of the To and Subject rows. It now opens below the cursor, flips above only when there isn\u{2019}t room below, and never covers what you are typing.",
            ]),
        ReleaseNote(
            version: "0.0.79",
            date: "September 2026",
            headline: "Your Google sign-in details take effect right away \u{2014} and a calmer status line",
            changes: [
                "If you added your own Google sign-in details after 0.0.78 and Gmail still wouldn\u{2019}t connect, that is fixed. Vireo went on using the settings it had read when it started up, so pasting in a client ID and secret looked like it did nothing \u{2014} the only way through was to quit and reopen. Now the connection picks them up the moment you save, which also means the advice in the error message actually works.",
                "The status line at the bottom of the message list shows one thing at a time. A background pass \u{2014} screening senders, updating contacts \u{2014} used to appear beside \u{201C}Last synced 2 minutes ago\u{201D} with a spinner of its own, and clicking \u{201C}Load all\u{201D} could add a third from the other end of the same row. There is now a single line, and only its words change.",
            ]),
        ReleaseNote(
            version: "0.0.78",
            date: "September 2026",
            headline: "Gmail sign-in is now your own \u{2014} and Vireo\u{2019}s source is public",
            changes: [
                "If you sign in to Gmail with Google, please read this one. Vireo no longer carries Google sign-in credentials of its own. Google caps an unverified app at 100 users \u{2014} for the lifetime of the app, a number that never resets \u{2014} so a shared credential inside a public download would quietly run out and strand everyone who came later. Instead each person registers their own, which takes a few minutes and is free: Settings \u{25b8} Servers \u{25b8} Gmail now has a Client ID and Client secret to paste into, and the Add Account screen walks you through creating them. Until you do, a Gmail account set to \u{201C}Sign in with Google\u{201D} will stop fetching new mail and say so. Gmail app passwords are unaffected \u{2014} if that is how your Gmail account signs in, nothing changes for you.",
                "Gmail is a server you can actually see now. It used to be invisible plumbing; it sits in Settings \u{25b8} Servers like any other, showing its Google sign-in credentials and the addresses it connects to. Your existing Gmail accounts move over on their own the first time you open this version \u{2014} nothing to set up, and every Gmail account shares the one entry.",
                "Adding a Gmail account is one step instead of two. The separate \u{201C}Sign in with Google\u{201D} button is gone: you fill in the account and press Save, and your browser opens for Google\u{2019}s consent screen at that point. If the sign-in doesn\u{2019}t go through, you land back on the form you were filling in with the reason on screen, and nothing half-finished is saved \u{2014} where before it was possible to save an account that could never actually connect.",
                "Vireo\u{2019}s source code is public. You can read every line, build it yourself, and see exactly what it does with your mail \u{2014} which for a program that holds your entire archive seems like the least it can offer.",
            ]),
        ReleaseNote(
            version: "0.0.77",
            date: "September 2026",
            headline: "One window per mail link \u{2014} and the composer lines up again",
            changes: [
                "Clicking a \u{201C}mail us\u{201D} link in your browser opened a second Vireo window beside the one you already had, both showing the same blank message. One link now fills the composer in the window you are already working in.",
                "The composer\u{2019}s header lines up again. 0.0.76 narrowed To, Cc, Bcc and Subject to the same reading width as the message body and centred the result \u{2014} which floated the labels into the middle of the panel and left Subject\u{2019}s underline running out past the ones above it. Those fields are full width again, so a long list of recipients has the whole panel to wrap into, and the writing area keeps its comfortable line length sitting flush with the left edge.",
            ]),
        ReleaseNote(
            version: "0.0.76",
            date: "September 2026",
            headline: "Easier to read at a glance \u{2014} unread mail, selection, badges, and a calmer reader",
            changes: [
                "Unread mail finally looks unread. A message\u{2019}s sender and subject are bold and full-strength until you read it, then step back to regular weight and a lighter tone \u{2014} so you can tell read from unread across the whole list without squinting at a font weight. The preview line under each subject is quieter too, so it stops competing with the subject for your eye.",
                "Selecting a message no longer paints the whole row solid pink. It is a soft accent wash with a clean bar on the left edge, so your selection stops fighting with every other pink control in the window, and the row\u{2019}s text keeps its normal colour. A small line under the search bar now says what you are looking at \u{2014} \u{201C}Inbox \u{00B7} All Accounts\u{201D}, \u{201C}Search: invoice\u{201D} \u{2014} and every count in the sidebar tells you on hover exactly what it counts.",
                "The list stopped stamping \u{201C}Trusted\u{201D} and \u{201C}OK\u{201D} on every message. Those were the routine outcome, and seeing them hundreds of times a day told you nothing new; only the exceptions still get a badge. The full story is one hover away, and the Assistant panel\u{2019}s per-message detail spells it out (\u{201C}Trusted sender \u{2014} on your allowlist\u{201D}). When the assistant does think a message might be spam, Vireo says so more carefully: \u{201C}Possible sender mismatch\u{201D} or \u{201C}Assistant thinks this may be spam,\u{201D} followed by the actual domains involved, instead of a flat verdict. The reader\u{2019}s From line now always shows the sender\u{2019}s real address under their name, so the evidence sits right next to the warning.",
                "The reader\u{2019}s toolbar used to trail off into a row of nine small icons. Reply, Reply All, Forward, flag, read, archive, trash and spam stay visible; everything you reach for occasionally \u{2014} translate, snooze, move, labels, save as, view source, print, unsubscribe, report \u{2014} lives behind one labeled More menu. A finished summary now shows just its first sentence with a chevron for the rest, spam warnings are one line with a Details link, and blocked remote images no longer draw a big empty slab for every tracking pixel and social icon \u{2014} tiny ones draw nothing, the rest get a box the size of the image. Load Images is a quiet grey pill now instead of a second pink button.",
                "The composer tells you your draft is safe: a small \u{201C}Saved to Drafts \u{00B7} just now\u{201D} caption sits beside the title and updates as you type. The unlabeled arrow in the corner is now a plain Close button \u{2014} it still tucks the draft away as a pill, but now it says so. Discard is quiet grey text instead of red beside Send; the red is saved for the \u{201C}are you sure\u{201D} dialog. The clock beside Send reads \u{201C}Schedule\u{201D} until you book one, then the footer spells out when (\u{201C}Sends Tue 9:00 AM\u{201D}), and the writing area settles at a comfortable reading width instead of stretching edge to edge.",
                "Hover the Accounts, Nests, or Flocks headers in the sidebar and each now explains what it is: an account is a mailbox you signed in to, a Nest is a saved search you wrote, a Flock is mail the assistant sorted by kind. The Nests and Flocks headers also say \u{201C}\u{00B7} unread\u{201D}, so a number like 89 doesn\u{2019}t need a hover to make sense.",
                "A second look at the running build tightened a few things. Read messages are no longer washed out \u{2014} still a step quieter than unread, just not so faint you have to squint. The scope line moved up to sit right above the search field, with filters and sort as one clean line underneath, and the sparkle \u{201C}summarize this view\u{201D} button gave up its prime spot beside the search box \u{2014} it lives in View \u{25B8} Summarize This View now. Minimized draft pills float over the reading pane even when the assistant drawer is open, instead of covering the assistant\u{2019}s own controls.",
                "Report-style tables in the reader get real column padding and, when they\u{2019}re wider than the message, their own horizontal scrollbar \u{2014} instead of every column being squeezed to the same width. A sender\u{2019}s \u{201C}don\u{2019}t wrap this\u{201D} hint on a numeric cell is honoured. When an AI summary just restates the subject line, the strip shrinks to a small \u{201C}Summary\u{201D} label instead of repeating what you already read. And the yellow \u{201C}Flag?\u{201D} badge on mail the assistant thinks might be spam now reads \u{201C}Review\u{201D}, spelled out as \u{201C}Needs review\u{201D} wherever you look at one message\u{2019}s details.",
                "In the composer, \u{201C}Saving\u{2026}\u{201D} resolves to \u{201C}Saved to Drafts\u{201D} noticeably faster, and closing, minimizing, or popping out a draft always finishes the save first. The slash menu (type / in a message) is grouped into Formatting and Templates, searches as you type \u{2014} /bul, /quote, or a template\u{2019}s name \u{2014} and only opens at the start of a line, so it won\u{2019}t pop up in the middle of a path or URL. Template rows preview what they\u{2019}ll insert, \u{201C}Quote\u{201D} is now \u{201C}Block quote\u{201D} everywhere in compose so it can\u{2019}t be confused with the quoted original below the editor, and the empty editor now hints: \u{201C}Type / for formatting and templates.\u{201D}",
            ]),
        ReleaseNote(
            version: "0.0.75",
            date: "September 2026",
            headline: "Flock counts stop counting mail you already deleted",
            changes: [
                "A Flock could show three unread over an inbox with nothing unread in it \u{2014} and every message behind that number was mail you had already thrown away. Vireo keeps a private copy of each message so a server that loses your mail can never take it with it, and the Flocks were quietly counting those copies alongside your real mail. They don\u{2019}t anymore: a Flock counts what is actually in your mailbox, the same as every other badge in the sidebar.",
                "Nests that look beyond the inbox were reading the same ghosts, and are fixed with them \u{2014} as are Nest groups. Nothing was deleted to make this true, and nothing changed about what a Flock or a nest is for; the numbers just match the mail again.",
            ]),
        ReleaseNote(
            version: "0.0.74",
            date: "September 2026",
            headline: "One message, many folders \u{2014} and a folder list shaped like your mail",
            changes: [
                "Your nested folders are finally a tree. A Gmail sub-label like \u{201C}Work/Clients\u{201D} used to land in the sidebar as one flat row with a slash in its name, and there was no way to make one from Vireo at all. Now they nest, fold, and reorder among their siblings \u{2014} and you can create one by typing a slash: \u{201C}Work/Clients\u{201D} makes Clients inside Work, on the server too.",
                "A message can live in more than one folder. That is what Gmail calls a label, and over IMAP it is the same thing \u{2014} so Vireo just calls it a folder and gives you a second verb for it. \u{201C}Move to Folder\u{201D} puts mail somewhere and takes it out of where it was; the new \u{201C}Add to Folder\u{201D} leaves it where it is and gives it another home. The folders a message is in show as coloured pills beside its subject in the list, and under the subject when you open it.",
                "Removing a message from a folder never loses it. If that folder was the only place the message lived, it moves to your archive instead of being deleted \u{2014} the same thing Gmail does by keeping a copy in All Mail \u{2014} and the undo toast tells you where it went. You will not see a warning about it, because there is nothing you need to decide.",
                "The folder list now reads the way you actually think about it: the mailboxes every account has \u{2014} Inbox, Archive, Sent, Drafts, Junk, Trash \u{2014} then a little air, then a collapsible \u{201C}Folders\u{201D} group for the ones you made. Server-side oddities stay out of it, and INBOX is finally spelled Inbox.",
                "Workflows can file mail into a folder without moving it, and remove it from one, with the same safety rule. Connected agents can too, and they can see your folder tree \u{2014} including which folder is a subfolder of which \u{2014} for the first time.",
            ]),
        ReleaseNote(
            version: "0.0.73",
            date: "September 2026",
            headline: "Quoted history gets out of the way \u{2014} one quiet dot-dot-dot per message",
            changes: [
                "In a conversation, the history under each reply is the thread itself \u{2014} so it stays folded. A one-word \u{201C}Confirmed\u{201D} used to arrive with its entire quoted chain unfolded (the \u{201C}almost all quote\u{201D} rule firing on every short reply); in the thread view nothing pre-expands anymore. A message opened on its own still unfolds when the quote really is the message.",
                "One message, one fold. Some mail apps \u{2014} iPhone Mail especially \u{2014} split the quoted history into several fragments, and Vireo dutifully stacked a pill on every one of them: an \u{201C}On Sep 2, Luan wrote:\u{201D} sliver here, the actual message there. Fragments now gather behind a single fold, attribution and content together, exactly as one quoted message.",
                "And the pill itself slimmed down. The centered capsule sitting on a full-width rule read like a section divider stamped on every message; folded history is now a small \u{201C}\u{2022} \u{2022} \u{2022}\u{201D} tucked under the reply, the mark you already know from every other mail app. Click it and the history opens with a quote bar and a \u{201C}Hide quoted message\u{201D} pill to fold it back \u{2014} and VoiceOver still announces it by its full name.",
            ]),
        ReleaseNote(
            version: "0.0.72",
            date: "August 2026",
            headline: "The pop-out composer keeps its address book \u{2014} and stops crashing to prove it",
            changes: [
                "Typing an address in a separate compose window \u{2014} including every new message, if you\u{2019}d chosen \u{201C}New messages open in a window\u{201D} \u{2014} crashed Vireo on the very first character. The address autocomplete\u{2019}s contact book simply never made it into that window. It rides along now, and suggestions there work exactly as they do in the compose panel.",
                "Behind the scenes, every other window \u{2014} message, raw source, settings, and the rest \u{2014} was audited for the same class of failure and came back clean, with two near-misses defused before they could ever bite.",
            ]),
        ReleaseNote(
            version: "0.0.71",
            date: "August 2026",
            headline: "Quotes fold like they mean it \u{2014} and any forward opens in its own window",
            changes: [
                "Collapsing a quoted reply now actually gives the space back. The \u{201C}Show quoted message\u{201D} pill from last release revealed history fine, but folding it again left the message holding a page of blank space \u{2014} now the message glides shut to just what was written, and the pill honestly says \u{201C}Hide quoted message\u{201D} while the history is open.",
                "A short reply stays a short reply. \u{201C}No worries \u{2014} thanks!\u{201D} on top of a five-message chain used to arrive with the whole chain unfolded (and any signature logo in the quote forced it open too). Now only a message that is essentially nothing but quote arrives unfolded \u{2014} everything else waits politely behind the pill, with the revealed history dimmed a touch so your correspondent\u{2019}s words stay the loudest thing on the page.",
                "Replies from Outlook no longer dress up as \u{201C}Forwarded message\u{201D} cards. Outlook marks reply history and forwards with the same scaffolding, and Vireo took the bait \u{2014} an ordinary Re: thread could render every reply as a forward, fully unfolded. The message\u{2019}s own subject now settles it: Re: means reply history behind the pill, FW: still means a card.",
                "Every \u{201C}Forwarded message\u{201D} card grew an Open in New Window button \u{2014} inline forwards, plaintext forwards, and .eml attachments alike. The forwarded message gets its own window at full width, titled with its subject, pictures included, remote images blocked as always.",
            ]),
        ReleaseNote(
            version: "0.0.70",
            date: "August 2026",
            headline: "Forwarded mail shows what it carries \u{2014} nothing hides in the reader",
            changes: [
                "When someone forwards you something, the forwarded message is the message \u{2014} and now Vireo treats it that way. It renders as its own card in the reader, with who originally sent it, when, and under what subject, right below the sender\u{2019}s note. Before this release, the reader\u{2019}s quote-tidying could mistake the forwarded content for reply history and hide it entirely \u{2014} a forward could look like an empty email. Never again.",
                "Quoted history never disappears silently anymore. Where the reader used to remove the back-and-forth under a reply, it now folds it behind a quiet \u{201C}Show quoted message\u{201D} pill \u{2014} one click reveals it right in place, in the thread view too. And a message that\u{2019}s almost all quote arrives already unfolded, because there the quote is the point.",
                "\u{201C}Original\u{201D} now means original, everywhere. The unstyled view used to quietly tidy quotes in conversation view; it no longer touches the message at all \u{2014} what the sender sent is exactly what you see.",
                "Mail forwarded as an attachment (a .eml file) used to be a chip and nothing more. Now the attached message renders right in the reader \u{2014} headers, body, its own attachments listed \u{2014} with remote images blocked as always, and the chip still there if you want the file.",
                "And a courtesy restored: when Vireo suspects a message might be spam, it now holds off on summarizing it \u{2014} no \u{201C}Summarizing\u{2026}\u{201D} over a message you haven\u{2019}t vouched for. Answer the Spam? question and the summary machinery comes right back.",
            ]),
        ReleaseNote(
            version: "0.0.69",
            date: "August 2026",
            headline: "One chip for the whole book club \u{2014} mailing lists arrive",
            changes: [
                "Settings \u{25B8} Composing \u{25B8} Mailing Lists: import a CSV of people \u{2014} Vireo reads the columns, shows you exactly who it found (and names any row it has to skip, by line) \u{2014} or start an empty list and fill it as you go. Then type the list\u{2019}s name in To, Cc, or Bcc and one chip stands for everyone in it. The chip stays a chip: membership is read the moment the mail actually sends, so editing the roster updates every draft \u{2014} even one scheduled for next week.",
                "Lists grow the way lists actually grow: right-click any address chip anywhere in Vireo and choose Add to Mailing List, add people by name in Settings with the same autocomplete the composer uses, or reach for Message \u{25B8} Add Mailing List while composing.",
                "Named the team \u{201C}LDN 2026-2027 B3\u{201D} and can only remember it\u{2019}s the hockey list? Give it \u{201C}Also matches\u{201D} words \u{2014} hockey, team \u{2014} and typing any of them finds it, with the suggestion showing which word matched.",
                "Lists sort into folders exactly like templates do: drag to reorder, drag one onto a folder to file it, right-click for New Folder. And a chip\u{2019}s right-click menu has the escape hatches \u{2014} Expand to Members for a one-off \u{201C}everyone except\u{2026}\u{201D} send; Move to Bcc when the roster shouldn\u{2019}t be public.",
            ]),
        ReleaseNote(
            version: "0.0.68",
            date: "August 2026",
            headline: "Nests tuck away their filters \u{2014} and the menu bar learns every trick",
            changes: [
                "A Nest is a saved search, but it doesn\u{2019}t have to look like one. The band of filter conditions atop a smart mailbox now folds down to a quiet \u{201C}3 conditions\u{201D} pill \u{2014} click the chevron to tuck it away, click the pill to unroll it. Every view remembers its own choice, and the search itself always applies, folded or not.",
                "Change Flock now works on a whole selection: pick several messages, right-click, and re-file them all at once \u{2014} or choose \u{201C}Always File These Senders Here\u{201D} and every sender in the selection gets a standing rule, no model guesswork.",
                "Every message command now lives in the menu bar, not just the right-click menu: View \u{25B8} View Raw Source (\u{2325}\u{2318}U), Forward, Flag, Mark as Read or Unread, Move to Folder, Mark as Spam, Change Flock, Open in New Window \u{2014} with keyboard shortcuts to match. Select a message and reach for the menu you\u{2019}d expect; it\u{2019}s there.",
            ]),
        ReleaseNote(
            version: "0.0.67",
            date: "August 2026",
            headline: "Previews stick to the message \u{2014} and image-only mail stops going blank",
            changes: [
                "The one-line AI summary under a message sometimes slipped into talking like a spam filter \u{2014} \u{201C}Domain mismatch; bill due July 28\u{201D} on a perfectly real bill. That judgment now stays where it belongs, in the assistant\u{2019}s own log: any summary that reads like analysis instead of the message is thrown out and rewritten from a clean pass, and previews already stored that way are cleaned up once, automatically. What you see under a message is what the message says \u{2014} never what the filter thought of it.",
                "Marketing mail that\u{2019}s nothing but pictures used to render a silent blank page in Reader view while remote images were blocked. Now it says so \u{2014} \u{201C}No content for Reader view\u{201D} \u{2014} with Show Original one click away.",
                "And behind the scenes, the release pipeline now verifies every packaged build actually contains the Gmail sign-in key 0.0.66 restored \u{2014} checked twice, shipped once.",
            ]),
        ReleaseNote(
            version: "0.0.66",
            date: "August 2026",
            headline: "Gmail sign-in, restored",
            changes: [
                "0.0.65 shipped without the key Vireo uses to keep Gmail sign-ins fresh, so Gmail accounts stopped syncing with \u{201C}the server rejected the sign-in.\u{201D} This release restores it \u{2014} your account reconnects on its own, no re-authorization needed \u{2014} and our release process now refuses to package a build without it, so this can\u{2019}t happen again.",
            ]),
        ReleaseNote(
            version: "0.0.65",
            date: "August 2026",
            headline: "Writing help in your voice \u{2014} from an AI you choose",
            changes: [
                "The composer grew a writing assistant. The sparkles menu next to the paperclip drafts an email from a plain instruction, proofreads, translates, or rewrites your text \u{2014} friendlier, firmer, shorter, or however you ask. Everything arrives as a proposal you apply or discard: nothing ever changes your draft until you say so. And it reads the message you\u{2019}re answering, so \u{201C}reply saying I can\u{2019}t make Thursday\u{201D} actually knows what Thursday is.",
                "Bring your own AI. Settings \u{25B8} AI Assistant now has a providers list \u{2014} Apple Intelligence on this Mac, your own Ollama server, the Claude API, or any OpenAI-compatible endpoint \u{2014} and every AI task (screening, summaries, compose, translation) can point at a different one. API keys live in the macOS Keychain, never in a config file.",
                "Drafts can sound like you. Vireo studies your own sent mail \u{2014} on this Mac, per account, no AI call \u{2014} and distills how you write: your greeting, your sign-off, your rhythm. Writing help then matches it. You can see exactly what it learned in Settings, relearn it, route the analysis to a provider you trust instead, or switch the whole thing off.",
                "Translate any message where it sits. Pick a language from the reader\u{2019}s translate menu and the message re-renders in place \u{2014} in a thread, just that message \u{2014} with one line above it offering the original back. Each translation is saved with the message, so it\u{2019}s never paid for twice and it\u{2019}s still there tomorrow.",
                "The keyboard works wherever you are. R replies, E archives, # trashes, S flags, U toggles read, ! marks spam \u{2014} now from the reader, the list, anywhere in the window, not only with the list focused. The right-click menu shows each key so you can learn them as you go.",
                "Mail Gmail cleans out of Trash and Spam after 30 days no longer shows up in Fallen \u{2014} that\u{2019}s intentional housekeeping, not a lost message.",
                "Some formatted mail (sign-in links, receipts) rendered completely blank \u{2014} a hidden-text trick those emails use for layout was being over-cleaned. They read normally now.",
            ]),
        ReleaseNote(
            version: "0.0.64",
            date: "August 2026",
            headline: "Fast where you feel it \u{2014} and every link shows its hand",
            changes: [
                "Workflows now catch mail that arrived while Vireo was closed. A workflow that files your morning newsletter used to work only if Vireo was running when it landed \u{2014} mail from the hours in between quietly stayed put. Now the first sync after launch runs your workflows over exactly what you missed: nothing more, nothing twice, and never a storm \u{2014} a first-time setup or a newly added account still downloads its history untouched.",
                "When a workflow files a message, it leaves the list instantly. \u{201C}Run Workflow\u{201D} on a message used to act immediately but linger in the list for a beat \u{2014} now anything a workflow moves, archives, or trashes vanishes the moment it acts, the same as pressing the button yourself.",
                "Hover any link to see where it really goes. A small capsule at the bottom of the reader shows the true destination \u{2014} the site in bold \u{2014} before you click. And when a link\u{2019}s text says one domain but points at another (the oldest phishing trick there is), the capsule says so in orange: Text shows \u{201C}paypal.com\u{201D} \u{2014} goes to somewhere-else.example.",
                "Vireo got noticeably faster. Launch no longer freezes on big mailboxes (a nine-second stall on a 145,000-message store is now under one), previews and assistant verdicts moved to a proper database that never rewrites itself wholesale, and the background housekeeping that used to make the app feel sluggish right after a relaunch now touches only what actually changed.",
                "Small things, straightened: archiving or trashing a one-message conversation now says \u{201C}message,\u{201D} not \u{201C}thread\u{201D}; and the reader\u{2019}s view pin sits on a proper visible button beside the Reader / Original switch.",
            ]),
        ReleaseNote(
            version: "0.0.63",
            date: "August 2026",
            headline: "The reading pane goes wide \u{2014} and spam waits for your word",
            changes: [
                "Put the reading pane where you like it. View \u{25B8} Reading Pane (or Settings \u{25B8} Appearance) moves the reader below the message list \u{2014} and the list switches to a classic single-line column view: a From | Subject | Date header with draggable column widths, one message per line, and the sync bar tucked at the very bottom of the window like a proper status bar. Drag the divider between the panes to share the space; every width and height you choose is remembered, separately for each layout.",
                "Vireo\u{2019}s spam filter now asks instead of acting. When the built-in filter suspects a message, it stays right in your inbox wearing a small \u{201C}Spam?\u{201D} tag \u{2014} nothing is hidden or moved until you decide, or your mail server files it first. Open the message and answer in one click: Mark as Spam files it and teaches the filter; Not Spam clears the tag and vouches for the sender. And anything an earlier version filed away locally that your server never heard about comes back to your inbox with the tag \u{2014} from now on, Vireo\u{2019}s Spam folder always agrees with your server\u{2019}s.",
                "Summaries describe the message, never the verdict. When the assistant judged something spam, its summary line could read like an accusation \u{2014} \u{201C}transaction mismatch; sender domain does not match\u{201D} \u{2014} even on mail that wasn\u{2019}t spam at all. The judging now stays with the verdict where it belongs, summaries only ever say what the message says, and any old accusatory lines quietly heal back to the message\u{2019}s real text.",
                "The View menu grew up. Reading Pane, Text Size, Theme, how messages open, the list\u{2019}s preview line, and quick Show/Hide toggles for summaries, badges, and Flocks \u{2014} all in the View menu, always in perfect agreement with Settings \u{25B8} Appearance.",
            ]),
        ReleaseNote(
            version: "0.0.62",
            date: "August 2026",
            headline: "Read what you\u{2019}re answering \u{2014} and gone means gone",
            changes: [
                "Reply with the original in view. When you reply or forward, the message you\u{2019}re answering now sits in its own pane right beside the composer \u{2014} scrollable, readable, images blocked until you ask (same as the reader). Slide it away with the sidebar button at the top of the composer and the drawer closes without your writing space moving an inch; the button brings it back whenever you want it.",
                "Discarded drafts stay discarded. Discarding a draft while your mail server was unreachable used to bring it back from the dead \u{2014} the next sync resurrected it as a phantom in the thread that Discard couldn\u{2019}t kill. Vireo now remembers every discard and keeps finishing the job until the server has truly heard it, however flaky the network was in the moment.",
                "Snoozing a reminder means \u{201C}remind me later.\u{201D} When a reminder\u{2019}s notification pops up, its button now says what it does \u{2014} Remind Me in 1 Hour \u{2014} and it only resets the reminder\u{2019}s clock. The message stays right where it was; nothing quietly leaves your inbox anymore. (Snoozed mail returning still offers Snooze 1 Hour, which re-snoozes it \u{2014} that one means it.)",
                "Previews always read like mail. A brand-new draft\u{2019}s preview line could briefly show raw code instead of its words \u{2014} previews now always show the message\u{2019}s actual text, and any old garbled ones quietly fix themselves.",
            ]),
        ReleaseNote(
            version: "0.0.61",
            date: "August 2026",
            headline: "Not Spam sticks the landing",
            changes: [
                "Rescuing a message with Not Spam now reliably earns it a fresh summary and its Flock. The re-check used to race the rescue itself \u{2014} the message\u{2019}s file moves out of Spam the instant you click \u{2014} and when the race went badly, the row kept the old \u{201C}why this was flagged\u{201D} text where the summary belongs, with no Flock icon. The re-check now waits for the move to settle instead of giving up.",
                "And it heals the past: on launch, Vireo finds messages you\u{2019}d already rescued that never got their Flock \u{2014} today\u{2019}s casualties included \u{2014} and quietly finishes the job.",
            ]),
        ReleaseNote(
            version: "0.0.60",
            date: "August 2026",
            headline: "Flock colors, from Vireo\u{2019}s own palette",
            changes: [
                "Flock colors now come from Vireo\u{2019}s own palette \u{2014} the same seven light-and-dark-tuned colors you pick when styling a nest \u{2014} instead of stock system tints. Personal is blue, Calendar amber, Security raspberry, Receipt green, Travel violet, Newsletter teal, Promotion orange; Notification stays quietly neutral, like an unstyled nest.",
            ]),
        ReleaseNote(
            version: "0.0.59",
            date: "August 2026",
            headline: "Flocks find their colors \u{2014} and setup never floods you",
            changes: [
                "Adding an account never storms you. A new account\u{2019}s whole history \u{2014} years of it \u{2014} syncs in quietly now: no wall of \u{201C}new message\u{201D} notifications for mail from 2021, and nothing crazy happens behind the scenes (the assistant classifies only your recent inbox, a little at a time, never your whole archive). And new-mail notifications start OFF \u{2014} you turn them on when you want them, in the setup wizard or Settings \u{25B8} Notifications.",
                "Flocks have color. The sidebar Flocks now each carry their own tint \u{2014} Personal blue, Security red, Receipt green, and so on \u{2014} so you find the one you want at a glance. The message list stays calm and neutral, as it should. Two new switches in Settings \u{25B8} Appearance: hide Flocks entirely, or keep them but drop the little category icon from the message summary line.",
                "The assistant sorts more accurately. A deterministic security check plus sharper prompts lifted Flock accuracy to 86% on our eval \u{2014} and you can see it for yourself: Settings \u{25B8} Assistant \u{25B8} Test my model runs your own model against a labeled set and shows exactly what it got right.",
                "Wrong Flock, made right \u{2014} everywhere. Change Flock now lives in the shared message menu (list and reader), \u{201C}Always file this sender here\u{201D} makes it a standing rule, and Settings \u{25B8} Assistant lists every sender rule so you can see and prune them. Rescue a message from Spam with Not Spam and it earns the right Flock on the way back.",
                "A calmer Settings. Every panel now uses the same tidy pill selectors that slide between choices, and the long explanations tuck behind a small \u{24D8} you tap only when you want them \u{2014} the screens read at a glance again.",
                "The reader got quicker and smoother. Switching a message between Reader and Original now slides instead of snapping, and the reader itself is noticeably more responsive.",
                "Sharper spam sense. Vireo now catches \u{201C}snowshoe\u{201D} spam \u{2014} a sender whose name claims to be postal, delivery, tracking, or billing while its address is a string of random letters \u{2014} even when the domain isn\u{2019}t a look-alike.",
            ]),
        ReleaseNote(
            version: "0.0.58",
            date: "August 2026",
            headline: "Your inbox sorts itself into flocks \u{2014} and you get the last word",
            changes: [
                "Flocks. When the assistant is on, it sorts your mail by KIND \u{2014} Personal, Calendar, Security, Receipt, Travel, Newsletter, Promotion, Notification \u{2014} into a new FLOCKS section in the sidebar. Click a flock to see just that kind of mail, each with its own unread count. Hide the ones you don\u{2019}t care about (right-click \u{25B8} Hide) and bring them back from \u{201C}Show hidden.\u{201D} The moment you turn it on, your already-reviewed mail files into flocks too \u{2014} no waiting.",
                "Wrong flock? You decide. Right-click any message \u{2014} or use the reader\u{2019}s \u{2026} menu \u{2014} and Change Flock re-files it on the spot. Choose \u{201C}Always File This Sender Here\u{201D} and every future message from that sender lands in the right flock automatically, with no model guesswork. What you set by hand is the last word \u{2014} the assistant never overrides it.",
                "Receipts mean money. A message files as a Receipt only when it actually names an amount \u{2014} an order confirmation or shipping update with no dollar figure is a Notification now, not a receipt.",
            ]),
        ReleaseNote(
            version: "0.0.57",
            date: "August 2026",
            headline: "Mail files itself before you see it \u{2014} and pictures just work",
            changes: [
                "Workflow-filed mail no longer flashes through your inbox. When a message arrives and one of your workflows moves, archives, or deletes it, that happens BEFORE the inbox draws \u{2014} the way Apple Mail files rules. You never see mail you asked not to see. (Workflows that ask the assistant to decide still run right after the message appears \u{2014} a model can\u{2019}t answer before the paint.)",
                "Pictures, actually properly this time. A photo attached from a phone \u{2014} the most common image email there is \u{2014} used to render nowhere in Vireo: not in the message, not as an attachment, and a forward quietly dropped it. Every image in a message now shows: attached photos render inline below the text (iPhone HEIC included), forwards carry them, blocked remote images show a visible \u{201C}Image blocked\u{201D} placeholder instead of nothing, and Load Images only appears when a message actually has remote images to load. A message that went blank after your Mac slept now restores itself, too.",
                "Some mail won\u{2019}t let you leave. When a sender\u{2019}s unsubscribe link is broken \u{2014} or was never real \u{2014} Report Spam\u{2026} on the message works out who actually put it on the wire from the message\u{2019}s own headers, and sends them a standard abuse report. That\u{2019}s usually the sending platform (SendGrid, Mailchimp, Klaviyo\u{2026}), and they do terminate customers over it. Vireo shows you exactly who it\u{2019}s going to, why it picked them, and the full report, before anything is sent \u{2014} and anything resting on a claim the sender could have forged starts switched off. If you have a SpamCop account, add your submit address in Settings \u{25B8} Subscriptions and the sheet will offer to copy them too.",
                "Marking spam now also tells your mail server it was spam (the $Junk flag), not just which folder to put it in \u{2014} Fastmail, Proton, and Dovecot servers learn from it.",
                "A round of interface sweetness: the flag star gives a tiny pop when you flag something (and shows in the list instantly, even mid-sync); mode switches and filters are capsule controls now; copying your MCP snippet draws a small check; and scheduling a Send Later finally confirms itself \u{2014} a quiet \u{201C}Sending later \u{2014} 5:00 PM\u{201D} toast with the check drawing on.",
                "A one-time cleanup pass runs quietly after this update: a launch-timing bug could mark thousands of strangers as people you\u{2019}ve emailed, which quietly skewed spam filtering and the Human nest. This release fixes the cause and re-screens your mail against the corrected list \u{2014} you may notice a few busy minutes on first launch while it works.",
                "Small honesty fixes: the multi-select menu\u{2019}s read/unread verbs now say exactly what they\u{2019}ll do to the whole selection, and deleting unread mail properly records its \u{2318}Z undo (it silently didn\u{2019}t).",
            ]),
        ReleaseNote(
            version: "0.0.56",
            date: "August 2026",
            headline: "Group your nests \u{2014} and your agent can set up everything",
            changes: [
                "Nest groups. Gather related nests under a named group in the sidebar \u{2014} give it an icon and a color, drag nests in and out, and drop the group itself anywhere among your top-level nests. Click a group to see all its members\u{2019} mail as one combined view, with one badge counting the lot. Right-click empty sidebar space for New Nest Group.",
                "The sidebar had a design day: everything sits flush left with the disclosure chevron after the name (\u{201C}Personal \u{203A}\u{201D}, rotating smoothly when it opens), group members step in just a touch instead of a full column, row spacing is even everywhere, and a new Appearance setting can hide the icons on accounts inside groups for a tighter list.",
                "Search can finally see into Spam and Trash \u{2014} when you ask. Those folders have always been hidden from search results; now in:spam and in:trash search only there, and with:spam / with:trash run a normal search that includes them (\u{201C}from:boss with:spam\u{201D} finds the mail the filter grabbed). These work in the search bar, in saved Nests \u{2014} pin a rescue nest for an important sender whose mail keeps getting spam-filed \u{2014} and in workflow conditions.",
                "Workflows leave your Trash and Spam alone. A workflow condition never matches mail sitting in those folders unless it says in:trash or in:spam explicitly \u{2014} running a rule over your existing mail can no longer resurrect things you (or your server) threw away.",
                "For agents, the MCP server can now set up basically everything: create, update, rename, restyle, group, and delete Nests; create templates with fillable blanks and open drafts from them; enable or disable a workflow \u{2014} only after asking you in the conversation, and never one that would grant new webhook or model access (that stays in Settings); apply a workflow to existing mail or delete one, also only with your say-so; trigger a sync and wait for it; and see scheduled sends. Everything an agent does that touches your mail stays undoable with \u{2318}Z.",
                "Retroactive workflow runs now actually move old mail. Two long-standing bugs surfaced the first time an agent filed thousands of messages: backed-up (vaulted) messages could be mistaken for living in the backup rather than their real folder, and servers that separate folders with dots (very common) rejected moves involving nested folders. Both fixed \u{2014} bulk filing works against the whole store now.",
                "New account presets: Proton Mail (via Proton Mail Bridge), Yahoo, and AOL \u{2014} pick the provider and Vireo fills in the servers.",
                "Renaming things is safer: a renamed nest keeps its identity everywhere \u{2014} the sidebar selection follows, saved views stay attached, and nothing goes stale.",
            ]),
        ReleaseNote(
            version: "0.0.55",
            date: "July 2026",
            headline: "Everything you send looks right, whenever you want it sent",
            changes: [
                "Replies finally quote properly. When you reply to a rich HTML email, the recipient now sees their own message quoted below yours \u{2014} formatting, images and all \u{2014} under the standard \u{201C}On \u{2026} wrote:\u{201D} line, instead of a plain-text flattening of it. Want to trim the quote? The band below the editor has a one-way Edit as Text that melts it into editable text.",
                "Send Later. The clock beside Send offers smart times (This Evening, Tomorrow Morning \u{2014} and Monday Morning when a weekend is in the way) or any custom date and time. Scheduled mail waits in a new Scheduled nest in the sidebar; open one to review or edit it \u{2014} it stays scheduled, shows when it goes, and offers Send Now and Cancel Send. Sends fire while Vireo is running \u{2014} Apple Mail\u{2019}s model \u{2014} and one that came due while Vireo was closed goes out at next launch, with the usual undo window.",
                "Templates. Reusable messages live in Settings \u{25B8} Templates \u{2014} organized in folders, inserted by typing \u{201C}/\u{201D} and a name in the composer (or from the Message menu, or right-click). A template can fill the subject and recipients, and carry blanks: text, multi-line, dropdown choices, and dates in your choice of format. Blanks are asked Typeform-style in a footer bar \u{2014} type, Return, done, with Back to revisit \u{2014} while automatic ones ({{to.first}}, {{my.name}}, {{date}}) just fill themselves and stay live until you edit them.",
                "Templates compose: embed one template inside another \u{2014} keep your disclaimer as its own template, reference it anywhere, edit it once. Blanks inside an embedded template are asked along with the rest. Templates also export and import as files, so you can share them.",
                "Blanks are built visually: click any {{blank}} in the template editor and a side panel opens with a name field, a type picker, a real option-list editor with drag-to-reorder \u{2014} no syntax to memorize.",
                "A new Small text style \u{2014} fine print for disclaimers and trailing notes, in the format menu and as /small.",
                "Right-click any address chip \u{2014} in the composer\u{2019}s To/Cc fields or a message\u{2019}s header \u{2014} for the same menu everywhere: copy the address, start a new message, filter mail involving them.",
                "The vault can now let go: Settings \u{25B8} Backups \u{2019} new retention picker prunes vault-only copies older than 1, 2, or 5 years (Keep Forever remains the default, and mail visible in Fallen is never touched). Changing it tells you what the next sweep would remove before anything happens.",
                "Under the hood: scheduled sends survive relaunches safely (a failed send waits for you rather than silently retrying at 3am), attachments on saved drafts now survive relaunch too, and a batch of layout, focus and cursor fixes across the new surfaces.",
            ]),
        ReleaseNote(
            version: "0.0.54",
            date: "July 2026",
            headline: "Pictures, properly",
            changes: [
                "Images pasted into an email now actually send. Pasting looked fine in the editor, but the image was silently dropped on the way out \u{2014} only dragged-in images survived. Every route in (paste, drag, Services) now produces the same real, sendable image.",
                "Inline images are finally objects you can work with: click to select, drag a corner to resize (with a live size readout), or right-click for Small / Medium / Large / Original Size and Remove Image. Resizing also shrinks what you send \u{2014} a 4 MB screenshot sized down small no longer ships 4 MB.",
                "Privacy: images you embed are stripped of location, camera identity and capture metadata before sending \u{2014} automatically, losslessly, and disclosed: a quiet band in the composer names what was found, with a per-draft Keep Metadata override for the times you want it kept. Apple Mail, for comparison, sends it all.",
                "Received embedded images now display. Images pasted into a message by Apple Mail (or Vireo) arrived as a broken \u{201C}?\u{201D} \u{2014} the reader never learned their address scheme. It speaks it natively now, and big pictures open instantly. And a long-standing bug that quietly sent every inline image twice is fixed.",
                "The reader remembers how you like to look at things. Leave a thread and come back: it reopens in the view you left \u{2014} Reader or Original, images loaded or not. Like a sender\u{2019}s emails a certain way every time? Pin it: the pin beside the Reader/Original toggle saves a standing rule per sender (pink when the saved view is what you\u{2019}re seeing, amber when you\u{2019}ve wandered off it). Manage them all in Settings \u{25B8} Appearance.",
                "Fresh mail says \u{201C}Just now\u{201D} instead of \u{201C}0 mins. ago\u{201D}.",
                "Compose niceties: the whole To / Cc / Bcc / Subject line is now clickable (with the cursor telling you so), backspace in an empty address field selects the last recipient chip and a second press removes it, and the From menu is grouped by your account groups instead of one heading per address.",
                "Vireo starts in All Accounts, so what you see first is everything \u{2014} not whichever corner of the sidebar you last visited.",
                "For mail that was already in Trash or Spam when the server\u{2019}s own cleanup collected it: that\u{2019}s expected housekeeping now, not a loss \u{2014} it no longer piles up in Fallen. (Vault copies are kept regardless.)",
            ]),
        ReleaseNote(
            version: "0.0.53",
            date: "July 2026",
            headline: "Recovery, rehearsed",
            changes: [
                "Purgatory has a new name: Fallen \u{2014} the nest for mail that fell out of the nest. Same recovery room, same protections; only the name changed.",
                "Getting mail back now works at disaster scale. Restoring runs in batches with a progress bar and a Stop button in the footer, and it is safe to quit \u{2014} or crash \u{2014} in the middle: Vireo picks up exactly where it left off at the next launch, without duplicating a single message. We rehearsed the real thing before writing this sentence: a 100,000-message server wipe swept into Fallen in about two minutes and fully restored in about three, force-killed mid-restore and resumed clean, and round-tripped against a real IMAP server with every message re-uploaded exactly once.",
                "Restore to Original Folder. Fallen mail remembers where it lived, and the new second restore action puts it back there \u{2014} archived mail returns to Archive without flooding your inbox. Restore to Inbox is still there when you want everything somewhere visible.",
                "Right-click the Fallen nest itself for Restore All to Inbox or Restore All to Original Folders \u{2014} one gesture for everything, no matter how many messages there are or how many the list happens to be showing.",
                "If recovered mail belongs to an account you have since removed from Vireo, restoring now asks which account should adopt it \u{2014} pick one, or leave the mail safely in Fallen. Mail whose account still exists always goes back to its own account automatically.",
                "The sidebar\u{2019}s \u{201C}Show N hidden\u{201D} folders count now reflects folders that actually exist \u{2014} it could previously advertise hidden folders that revealing showed nothing of.",
            ]),
        ReleaseNote(
            version: "0.0.52",
            date: "July 2026",
            headline: "Mail your server can\u{2019}t lose",
            changes: [
                "Vireo now keeps its own copy of every message it has ever seen \u{2014} and it costs essentially nothing. Each message is stored once and referenced twice, so the vault takes up no meaningful space until the day something actually goes wrong. Nothing to set up: it is already protecting the mail you have.",
                "If a server ever loses mail \u{2014} a botched upgrade, a restore from an old backup, an account rebuilt from scratch \u{2014} those messages no longer disappear from your Mac when it syncs. They move to a new Purgatory nest in the sidebar, with their tags, dates and threads intact, and Vireo tells you it happened rather than letting years of mail quietly vanish behind a sync. (This is the situation that eats mail in practice: the server forgets, every client dutifully agrees, and the last copy is gone.)",
                "Anything in Purgatory can be put back. Select one message or a hundred and choose Restore to Inbox: Vireo returns them to your inbox and, on the next sync, uploads them back to the server \u{2014} so your phone and every other client get them again too. Mail that landed there because you deleted it deliberately somewhere else can be cleared with Delete Forever. Those are the only two actions Purgatory offers; it is a recovery room, not another mailbox.",
                "Deleting mail in Vireo still simply deletes it. Emptying a folder, deleting a folder, or removing an account are recorded as things you meant to do, so they never come back to haunt you in Purgatory \u{2014} only mail that disappeared without your say-so does.",
                "A new Settings \u{25B8} Backups pane shows how many messages are protected, how much disk the vault is genuinely using, and how many messages are waiting in Purgatory.",
                "You can now choose how messages open. Settings \u{25B8} Appearance \u{25B8} \u{201C}Messages open in\u{201D} picks Reader or Original, and a second switch decides whether flipping one message to the other view carries over to the next message you click. Previously that choice always stuck, so switching a single awkward message to Original quietly left everything after it in Original too.",
                "\u{2318}-click and \u{21E7}-click now select the way they do everywhere else on the Mac. \u{2318}-click adds or removes any row, and \u{21E7}-click selects the whole range from where you started \u{2014} click a message, \u{21E7}-click one four below it and you get all five; \u{21E7}-click further down and the range grows from the first message rather than from the last one you touched.",
                "Mail you send from one of your accounts to another of your accounts now arrives in the inbox. The copy Vireo saved when you sent it was claiming the message before the incoming copy landed, so it only ever appeared in Sent \u{2014} never where you were waiting for it.",
                "The list\u{2019}s preview line always shows something now: messages the assistant hasn\u{2019}t summarized fall back to the message text, and \u{201C}Preview length\u{201D} governs both, so the setting no longer looks like it does nothing.",
            ]),
        ReleaseNote(
            version: "0.0.51",
            date: "July 2026",
            headline: "Updates that update",
            changes: [
                "Software updates finally work the way they always should have. A new version now downloads quietly in the background, and only once it\u{2019}s ready does the sidebar show \u{201C}Relaunch to update\u{201D} \u{2014} one click and you\u{2019}re running it, with no waiting and no extra dialog. If you never click it, the update installs the next time you quit, so you simply open into the new version. (Previously the notification appeared before anything had downloaded, and clicking it popped open Vireo\u{2019}s installer window instead of just updating \u{2014} the button promised a relaunch it couldn\u{2019}t yet deliver.)",
                "Prefer to be asked first? Turn off \u{201C}Download updates in the background\u{201D} in Settings \u{25B8} Updates, and the sidebar will offer Install now or Install on quit when a new version is found \u{2014} nothing downloads until you choose.",
            ]),
        ReleaseNote(
            version: "0.0.50",
            date: "July 2026",
            headline: "The assistant explains itself",
            changes: [
                "The assistant panel is about the message you\u{2019}re reading. It used to show a second list of messages \u{2014} which, reasonably enough, read as a confusing duplicate of your inbox (the most visible rows were the mail it had already filed as spam, so they weren\u{2019}t even in the list beside it). Now selecting a message shows what the assistant thought of THAT message: the verdict, why it decided that, the one-line summary, and the model\u{2019}s raw response, with the same Mark as Spam / Not Spam buttons. The chronological feed of every decision is still there when you want it \u{2014} it\u{2019}s the \u{201C}Recent Activity\u{201D} tab beside \u{201C}This Message\u{201D}.",
                "When the assistant flags something, the yellow banner in the message now has a details button that opens the panel on that exact message \u{2014} so \u{201C}why does it think this is spam?\u{201D} is one click from the question, not a hunt.",
                "Long messages no longer defeat the on-device model. A big HTML ticket confirmation or receipt could overflow Apple Intelligence\u{2019}s context window, and the assistant would honestly skip it \u{2014} no verdict, no summary. Vireo now sends a trimmed excerpt (keeping the beginning and the ending, where the useful signal lives), and if the model still says the message is too long, it automatically retries with less until it fits. There\u{2019}s a new \u{201C}Message text per scan\u{201D} setting under Settings \u{25B8} Assistant \u{25B8} Engine if you want to send more or less than the default.",
                "Mail you delete on your phone now disappears from Vireo promptly. The delete always arrived within seconds, but the message could linger in the list for far longer while Vireo\u{2019}s index caught up \u{2014} and any action you took on that stale row quietly did nothing. The catch-up pass now runs on every sync instead of only when new mail arrives.",
                "Actions that can\u{2019}t be applied say so. If a message has moved or been deleted elsewhere and a Mark as Spam / Not Spam / Delete can\u{2019}t take effect, you get a plain explanation at the bottom of the list instead of a click that silently accomplished nothing.",
                "Marking something \u{201C}Not Spam\u{201D} after you\u{2019}ve deleted it on another device now teaches the assistant without dragging the message back out of the trash \u{2014} you deleted it on purpose; it stays deleted.",
                "A brief network hiccup at launch no longer reports a sync failure. When some accounts connect and others blip \u{2014} common when several accounts live on the same server \u{2014} Vireo quietly retries the ones that stumbled instead of showing an alarming error. A genuinely unreachable server still tells you right away.",
            ]),
        ReleaseNote(
            version: "0.0.49",
            date: "July 2026",
            headline: "Mail the instant it lands \u{2014} and find that finally finds",
            changes: [
                "New mail arrives in seconds, not minutes. Vireo now keeps a quiet listening connection to each account (IMAP IDLE), and the moment the server has something new it syncs just that inbox \u{2014} fast and targeted. The regular full sync still runs on your schedule as the safety net, and there\u{2019}s an off switch in Settings \u{25B8} Advanced if you want the old rhythm back.",
                "iCloud is now a first-class account type: pick iCloud, enter your address and an app-specific password (the add screen walks you through generating one), and Vireo fills in everything else. Under the hood this rode in on STARTTLS support \u{2014} so providers like iCloud and Proton Bridge that could only receive before can now send, too.",
                "Find in message \u{2014} \u{2318}F at last. A find bar searches the whole conversation you\u{2019}re reading: every match glows amber across all messages at once, the current match is unmistakable, Enter and Shift-Enter walk you match to match with the reader scrolling each one into view, and Esc clears it from anywhere. (\u{2318}G and \u{21E7}\u{2318}G step matches from the menu, too.)",
                "Calendar invitations get a real event card: date tile, event name, time in plain English, location, and a preview of the notes \u{2014} with Accept, Tentative, and Decline buttons that answer the organizer through a normal reply (undo window included). No calendar added, none planned: \u{201C}Open in Calendar\u{201D} hands the event to the app you already use. Messages carrying an event also show a small calendar icon in the message list.",
                "Send as any address you own. Accounts can now hold extra sender identities \u{2014} Gmail send-as aliases, plus-addresses, your custom domain \u{2014} and the composer offers a From picker whenever you have more than one. Replies automatically come from the address the mail was actually sent to.",
                "Unsubscribe grew up: it now lives where you\u{2019}d expect \u{2014} beside the sender\u{2019}s name in the reader and in every right-click menu \u{2014} not just in the assistant panel. Vireo also verifies the unsubscribe page actually loads (following redirects, where ad-blockers love to hide) before claiming success, and after a webhook unblock it finishes the job instead of leaving you at a dead tab.",
                "Vireo now asks about new-mail notifications during setup \u{2014} with the answer pre-set to yes \u{2014} and fresh installs notify out of the box. The rule it creates is a normal notification rule you can tune or delete in Settings \u{25B8} Notifications.",
                "Press \u{2318}/ (or Edit \u{25B8} Keyboard Shortcuts\u{2026}) for a reference card of everything the keyboard can do \u{2014} navigation, one-key triage, compose shortcuts, and the global commands.",
                "Smaller fixes with real teeth: dragged-out attachments keep their real filename (no more \u{201C}data\u{201D}); the reader toolbar folds gracefully instead of wrapping at narrow widths; the Workflows editor clears its preview when you switch workflows and wraps long condition chips; typing an alias and hitting Save now asks instead of silently dropping it; and a summary-in-reader toggle landed in Settings \u{25B8} App \u{25B8} Appearance.",
                "When Apple Intelligence declines to read a message (unsupported language, guardrails), Vireo now says so honestly \u{2014} a quiet \u{201C}Skipped\u{201D} in the activity log \u{2014} instead of recording a confident-looking verdict. Skipped mail still gets the regular spam filters.",
                "Under the hood: security hardening ahead of the open-source release (the OAuth sign-in listener now binds only to your Mac and validates a state token; the local assistant port refuses browser-origin requests; one-click unsubscribe requires HTTPS), plus a broad performance pass \u{2014} clicking and arrow-key navigation no longer redraw the whole window, long threads open with one process call instead of thirty, and first-run screening paces itself.",
            ]),
        ReleaseNote(
            version: "0.0.48",
            date: "July 2026",
            headline: "Restore from Trash \u{2014} and unsubscribes that fight back",
            changes: [
                "Trashed mail now shows a Restore button \u{2014} in the reader toolbar and every right-click menu \u{2014} wherever Trash used to be. One click returns the message to your inbox, and it works on mail that another app or device deleted too.",
                "\u{201C}Not Spam\u{201D} is honest now. Clicking it on a message you\u{2019}d already deleted (or that sat in the Spam folder) used to silently do nothing \u{2014} the filter never learned, and the sender kept getting flagged. Now it always trains the filter and permanently trusts the sender \u{2014} while leaving deleted mail exactly where you put it. Restore is the way back; \u{201C}Not Spam\u{201D} is a verdict, not a move.",
                "When your network\u{2019}s ad-blocker (Pi-hole, AdGuard Home) blocks an unsubscribe page, Vireo no longer opens a browser tab that\u{2019}s doomed to fail. A dialog names the block and offers real ways out: Vireo can fetch the page for you through secure DNS, press the page\u{2019}s confirm button on your behalf when there is one, fall back to an unsubscribe email \u{2014} or, with a webhook to your home automation, briefly unblock the domain and open the real page in your browser once it\u{2019}s reachable. Every path reports its true outcome on the subscription\u{2019}s attempt log, and Settings \u{25B8} Subscriptions documents the exact webhook request so you can build your own endpoint.",
                "Attachments can now be dragged straight out of a message \u{2014} onto your Desktop, into a folder, or into another app.",
                "Under the hood: all HTML parsing now runs through a single serialized gate, and the parsing library is pinned to an exact version \u{2014} defenses aimed at a rare crash pattern where memory corruption took the app down at random moments shortly after launch.",
            ]),
        ReleaseNote(
            version: "0.0.47",
            date: "July 2026",
            headline: "Forwards worth forwarding \u{2014} and a deep fix for macOS 14 and 15",
            changes: [
                "Forwarding now sends the original email \u{2014} formatting, layout, and embedded images intact \u{2014} instead of Vireo\u{2019}s plain-text rendering of it. The composer shows a \u{201C}Forwarding the original message\u{201D} band below your note, and the recipient sees the message the way its sender designed it. (Plain-text originals keep the old editable quote.)",
                "A major fix for Macs running macOS 14 or 15: the tools Vireo bundles for mail sync and search were being built for the newest macOS only, and on older systems the search engine could crash on the most ordinary operations \u{2014} silently, dozens of times a day, taking contact suggestions and mail-catch-up accuracy down with it. Every bundled tool is now built to run on every macOS Vireo supports, and the release process refuses to ship one that isn\u{2019}t.",
                "Unsubscribe now tells you whether it actually worked. Before, clicking Unsubscribe reported success no matter what the mailing list\u{2019}s server said. Now Vireo checks the answer: failures show up right on the subscription with a Retry button, and clicking any subscription opens its attempt history \u{2014} including the server\u{2019}s raw response \u{2014} so you can see exactly what happened.",
                "For diagnostics volunteers: crash reports now arrive with the complete picture \u{2014} every thread, not just the one that crashed \u{2014} which turns \u{201C}we think we know\u{201D} into \u{201C}we know\u{201D} for the hardest bugs. As always, this only applies if you\u{2019}ve opted into Diagnostics, and never includes mail content.",
            ]),
        ReleaseNote(
            version: "0.0.46",
            date: "July 2026",
            headline: "Menus that tell the truth \u{2014} and a launch crash, caught and killed",
            changes: [
                "Right-click menus now describe the message as it is right now. Reading a message marks it read \u{2014} but the menu on that very message still offered \u{201C}Mark as Read.\u{201D} Every context menu and triage icon now asks one shared source at the moment it opens, so labels like Read/Unread, Flag/Unflag, and Spam always match reality and always do what they say.",
                "\u{201C}Not Spam\u{201D} now appears everywhere it should: the right-click menu on a conversation\u{2019}s individual messages offered only \u{201C}Mark as Spam\u{201D} \u{2014} even inside the Spam folder, where rescuing is the only sensible move.",
                "Workflows no longer miss a beat. A message that arrived while a workflow pass was already running had its turn silently skipped \u{2014} and quiet syncs never re-checked, so the workflow could fire minutes late (right after an update, when the app is busiest, was the likeliest time). Skipped turns now queue an immediate follow-up, and every sync checks for missed work.",
                "Fixed a crash at launch that hit Macs using always-visible scroll bars \u{2014} including \u{201C}automatically\u{201D} mode with a mouse plugged in. The system\u{2019}s scroll-bar layout could chase its own tail until the app died before the window finished opening. Vireo now keeps its scroll bars in overlay style; your system-wide setting is untouched.",
            ]),
        ReleaseNote(
            version: "0.0.45",
            date: "July 2026",
            headline: "Your own words, not your echoes \u{2014} and spam decisions that finally stick",
            changes: [
                "Reading a thread no longer shows you your own reply twice. Some mail apps (iPhone Mail among them) quote the previous message without marking it as a quote, so the reader displayed the sender\u{2019}s two lines \u{2014} followed by your entire last message. Vireo now recognizes the \u{201C}On \u{2026} wrote:\u{201D} line and trims everything after it, while replies typed below a proper quote are left alone.",
                "Send now asks before delivering an empty message. If the body adds nothing of your own \u{2014} just the quoted conversation, your signature, or a few stray blank lines \u{2014} a quick \u{201C}Send anyway / Keep editing\u{201D} catches the premature \u{2318}\u{21A9}. Attaching a file, typing a single word, or pasting an image counts as content; deliberately empty sends (like one-click unsubscribe mails) are never questioned.",
                "Fixed a bug where spam decisions never stuck to certain messages \u{2014} anything whose sender wrote a malformed message ID (no angle brackets, a spammer favorite) was silently re-scanned by the junk filter on every sync, forever, and could never be filed. Those messages now get correctly identified, filed, and left alone. If a batch of old junk finally lands in your Spam folder after this update, that\u{2019}s the backlog clearing \u{2014} check it once for false positives.",
                "The troubleshooting bundle digs deeper: it now counts the assistant\u{2019}s new-mail query one condition at a time, so \u{201C}new mail never gets a verdict\u{201D} problems point at their exact cause. The assistant also logs when it finds nothing to review and when its mail query fails outright \u{2014} two silences that used to be indistinguishable.",
            ]),
        ReleaseNote(
            version: "0.0.44",
            date: "July 2026",
            headline: "The composer behaves \u{2014} and Vireo learns to explain itself",
            changes: [
                "Opening the composer no longer shoves the whole window up under the traffic lights. The sidebar, search bar, and message list stay exactly where they were while the panel slides over them.",
                "The pointer stopped flickering in the composer. It was reading the message underneath the panel \u{2014} hover a link in your draft and the cursor flapped between hand and arrow a hundred times. The covered message now holds still (a frozen snapshot) until you close the composer.",
                "New in Settings \u{25B8} Appearance: choose whether new messages open inline (the sliding composer) or in their own window. Replies stay inline \u{2014} they belong over the conversation they answer.",
                "\u{201C}Not Spam\u{201D} finally appears when you\u{2019}re browsing an account\u{2019}s actual Spam folder \u{2014} not just Vireo\u{2019}s unified Spam view. And rescuing mail that Gmail\u{2019}s own filter caught now actually works; before, the menu item was missing and the rescue would have silently done nothing.",
                "You can see a preview line under every message again \u{2014} even without the assistant configured. Rows show the message\u{2019}s opening text until AI summaries are available, and Settings \u{25B8} Appearance now tells the truth about which mode is in effect instead of showing a choice that was simultaneously selected and disabled.",
                "Settings \u{25B8} Appearance was rebuilt as clean label-and-control rows \u{2014} two sections, no walls of explanatory text. It also gained a Default app row: see what owns your email links and make it Vireo with one click.",
                "New in Settings \u{25B8} Diagnostics: \u{201C}Generate Troubleshooting Bundle\u{201D} packs everything needed to diagnose a problem \u{2014} settings, logs, connectivity checks, system facts \u{2014} into one zip you can attach to a bug report. The screen spells out exactly what\u{2019}s collected; message bodies, attachments, and passwords never are.",
                "When the assistant skips reviewing new mail, it now says why in the diagnostic log (spam detection off, model unreachable, another pass running) instead of declining silently \u{2014} the difference between a five-minute diagnosis and an afternoon of guessing.",
            ]),
        ReleaseNote(
            version: "0.0.43",
            date: "July 2026",
            headline: "Tune the assistant\u{2019}s voice \u{2014} and summaries that get to the point",
            changes: [
                "Summaries are much tighter: short, telegraphic lines that lead with the concrete detail \u{2014} amounts, dates, deadlines \u{2014} instead of politely restating the whole message. A model that rambles anyway gets asked once to cut it down.",
                "Two new boxes in Settings \u{25B8} Assistant put you in the prompt. \u{201C}Summary style\u{201D} is your taste \u{2014} phrasing, length, what to always include \u{2014} applied to every summary. \u{201C}Judging guidance\u{201D} is standing instruction for spam decisions, like telling it your own servers are never spam. Both are added verbatim to the prompt; Vireo\u{2019}s core rules still apply on top.",
                "Fixed summaries sometimes leaking the spam checker\u{2019}s reasoning \u{2014} a bill summary should never start with \u{201C}Mismatch\u{201D}; the analysis now stays in the verdict\u{2019}s reason, where it belongs. Also stripped stray punctuation some models tacked onto the end.",
                "Settings got simpler: the Folders and Groups panes are gone. Groups live where you use them \u{2014} the sidebar (create, rename, drag accounts in). Each account\u{2019}s special-folder roles (Sent, Trash, Drafts, Archive, Junk) moved onto the account\u{2019}s own edit sheet. Empty settings panes now share one clean, centered style.",
                "A message that hasn\u{2019}t been summarized yet no longer floats mid-row with a shrunken hover box \u{2014} rows keep their full height with content at the top.",
                "The sidebar toggle no longer floats over the launch splash or the first-run setup wizard.",
            ]),
        ReleaseNote(
            version: "0.0.42",
            date: "July 2026",
            headline: "Your Spam folder, actually visible \u{2014} and \u{201C}Not spam\u{201D} finally sticks",
            changes: [
                "Clicking a Spam, Junk, or Trash folder now shows what\u{2019}s actually in it. These folders\u{2019} contents were hidden from their own view \u{2014} a Spam folder holding thousands of messages showed an empty pane \u{2014} and during a background sync that empty pane claimed \u{201C}Performing initial sync,\u{201D} which read as the app eternally re-syncing. The unified group section\u{2019}s Junk and Trash items are fixed the same way, and opening a message from these folders now works too instead of a blank reader.",
                "Rescuing a message from Spam in another app finally sticks. If you clicked \u{201C}Not spam\u{201D} in Gmail, Vireo\u{2019}s next sync would move the message right back \u{2014} it couldn\u{2019}t tell a rescue from one of its own unfinished filings, and the two of you could fight forever. Vireo now recognizes a rescue and honors it: the message stays in your inbox, and the pending flag in the assistant clears itself.",
                "Spam filings on Gmail accounts now go to Gmail\u{2019}s real Spam folder even when a stray label named \u{201C}Spam\u{201D} exists \u{2014} filings used to land in the label, visible in neither Gmail\u{2019}s Spam nor Vireo\u{2019}s.",
                "\u{201C}Empty Folder\u{2026}\u{201D} now tells you how many messages it\u{2019}s about to delete. On a Spam or Trash folder it used to say \u{201C}0 messages\u{201D} \u{2014} and then empty the whole folder.",
                "Searching for tag:deleted now finds your trashed mail instead of returning nothing, matching how tag:spam already behaved.",
                "New in Settings \u{25B8} Appearance: hide the assistant\u{2019}s verdict pills on list rows if you prefer a quieter list. The summary line stays, and the Assistant panel still shows every decision.",
                "Small windows finally behave. When there isn\u{2019}t room for all three panes, the sidebar tucks itself away \u{2014} the toolbar button brings it back anytime, and it returns on its own when you widen. The reader keeps a readable width and pans sideways under a slim scroll bar instead of crushing its layout or spilling off the window\u{2019}s edge, including when the inspector squeezes it.",
                "In a narrow reader, the triage icons gather into a single \u{201C}\u{2026}\u{201D} menu with every action by name. Reply, Reply All, and Forward stay put on the left; Load Images and the Inspector toggle stay put on the right.",
            ]),
        ReleaseNote(
            version: "0.0.41",
            date: "July 2026",
            headline: "No more phantom errors in the assistant",
            changes: [
                "Fixed the assistant panel showing your summarized mail as \u{201C}Error.\u{201D} The panel had no name for a summary-only entry, so it painted most of the list gray with a Retry button that had nothing to retry \u{2014} even though nothing had failed and the model\u{2019}s work was fine all along. The panel now lists just the real decisions \u{2014} spam, not-spam, trusted \u{2014} and never mistakes a summary for a failure.",
                "Mail the assistant has summarized but not spam-checked now carries a subtle sparkles mark in the list, so a summarized message no longer looks untouched.",
            ]),
        ReleaseNote(
            version: "0.0.40",
            date: "July 2026",
            headline: "Apple Intelligence, meet your inbox",
            changes: [
                "The assistant can now run entirely on-device with Apple Intelligence \u{2014} no server to set up, nothing ever leaves your Mac, and it works on a plane. Pick your engine in Settings \u{25B8} Assistant (or in the setup wizard): Apple Intelligence, or an API endpoint you run, like Ollama. Summaries, spam detection, and workflow \u{201C}Ask model\u{201D} steps all ride whichever engine you choose.",
                "If your Mac supports Apple Intelligence but it\u{2019}s switched off, Vireo hands you a button straight to the right System Settings pane; hardware that can\u{2019}t run it simply shows the option grayed out with the reason.",
                "The assistant\u{2019}s call log now records which engine answered every request, so you can always audit where a judgment came from.",
                "New in Settings \u{25B8} Appearance: choose what each row\u{2019}s second line shows \u{2014} the opening text of the message (length adjustable) or the assistant\u{2019}s one-line summary. Previews are computed once and remembered, so the list never re-reads your mail.",
                "Fixed the false \u{201C}Vireo crashed last time\u{201D} report that appeared after a perfectly normal quit \u{2014} and the phantom \u{201C}app hanging\u{201D} reports triggered by closing the lid. Real crashes still report exactly as before.",
                "Settings got a visual pass: explanations now sit in quiet callout boxes with icons that match their subject, status pills align with their row\u{2019}s title, and every engine choice states plainly what data goes where \u{2014} with the privacy policy one click away.",
                "Fixed a race where reading a message the moment it arrived could knock it out of the spam scan entirely: opening mail renames its file on disk, and if the assistant was mid-pass it lost track \u{2014} silently. The message stayed in your inbox, unjudged, with no badge and nothing to retry. The assistant now re-finds a moved message and carries on.",
                "And when a message truly can\u{2019}t be processed, it now says so: an Error badge on the row and an entry in the assistant panel with Retry \u{2014} never again a silent shrug.",
            ]),
        ReleaseNote(
            version: "0.0.39",
            date: "July 2026",
            headline: "Spam rules you can see \u{2014} and a sync that fails one account, not all of them",
            changes: [
                "Correcting the spam filter now files a visible rule for that sender. The new Settings \u{25B8} Spam \u{25B8} Sender rules pane lists every decision you\u{2019}ve made, \u{2318}Z right after a correction retracts the rule it just wrote, and the assistant studies your recent corrections for a sender \u{2014} and their domain \u{2014} before judging new mail, so one lesson covers the whole family.",
                "Accounts sync independently now: one server having a bad morning no longer holds up everyone else\u{2019}s mail. When something does fail, the status names the account and says what\u{2019}s wrong in plain language \u{2014} \u{201C}sign-in was rejected, reauthorize in Settings\u{201D} \u{2014} instead of a raw sync error.",
                "Vireo now keeps rotating backups of your mail\u{2019}s tags \u{2014} read state, spam verdicts, snoozes \u{2014} and watches every sync for the rare server-side reset that can wipe them. If that ever happens, a banner offers to restore from the latest backup; nothing restores without your click.",
                "Drafts survive the round trip intact: reopen one and your formatting, headings, links, and attachments are all still there, and the composer autosaves continuously while you type.",
                "Messages whose assistant verdict failed \u{2014} a busy model, a timeout \u{2014} now retry automatically on the next launch instead of wearing an error badge forever. Vireo also asks the model server to stay warm between passes, ending the cold-start stalls after a quiet stretch.",
                "Agents connected over MCP can do much more: browse and manage folders, set and cancel reminders, work with drafts, run a workflow on a selection like a macro, and fetch a message\u{2019}s raw source \u{2014} nine new tools, same consent gates as always.",
                "Noticeably snappier everywhere: Vireo\u{2019}s core state was split into focused engines, so clicking, typing, and scrolling no longer compete with background housekeeping.",
                "On smaller displays, the reader\u{2019}s Reply / Reply All / Forward buttons drop to icons instead of wrapping onto a second line.",
            ]),
        ReleaseNote(
            version: "0.0.38",
            date: "July 2026",
            headline: "Workflows that know what day it is \u{2014} and an assistant that remembers your no",
            changes: [
                "Workflows can fire on more than \u{201C}mail arrives\u{201D} now: run one every day at a set time, when a reminder wakes, when you send mail (not just receive it), or on demand \u{2014} right-click any selection and run a workflow like a macro. The preview pane shows exactly what a scheduled run would find and do before it ever runs.",
                "New \u{201C}Ask model\u{201D} workflow action: point a step at your assistant to read a message and hand back something later steps can use \u{2014} an invoice\u{2019}s due date, a one-line take, whatever you ask for. Each workflow gets its own daily call budget you set once when you enable it; running out just skips quietly until tomorrow, never a flood.",
                "Your spam corrections are permanent now. Mark something not-spam (or spam) and Vireo will never flip that verdict back on its own \u{2014} not on retry, not after a resync, not ever, until you say otherwise.",
                "Drafts finally act like drafts: reopen one straight back into the composer, discard it with a click or the Delete key, and it shows up labeled correctly everywhere instead of masquerading as sent mail.",
                "\u{201C}View Raw Source\u{201D} is available everywhere now \u{2014} the message list, the reader, even trashed and spam mail \u{2014} for the exact bytes that arrived.",
                "Faster where it matters: typing in search never lags behind you anymore, and the blank-summaries stall right after a cold launch is gone.",
                "Compose fixes: long quoted replies scroll all the way now, and the pointer stops showing the wrong cursor over content hidden behind the compose panel.",
            ]),
        ReleaseNote(
            version: "0.0.37",
            date: "July 2026",
            headline: "The assistant panel grows up \u{2014} and your mail always loads",
            changes: [
                "The AI panel is now a real resizable pane: drag the divider between it and the reader and the reader makes room \u{2014} the sidebar, message list, and panel keep their widths, and nothing ever collapses off-screen. Its width and open/closed state are remembered across launches.",
                "A conversation can never refuse to load. If Vireo\u{2019}s local index drifts out of step with a message file \u{2014} a message that was moved, or one you just sent \u{2014} it now reconciles and recovers on the spot instead of showing a blank reader.",
                "New Settings \u{25B8} Updates: see the version you\u{2019}re running, check for updates on demand, and turn automatic update checks on or off \u{2014} all in one place, instead of buried in Diagnostics.",
                "A workflow that files mail into a brand-new folder now creates and subscribes that folder properly (locally and on the server), so it shows up right away instead of briefly vanishing.",
                "Notification pipelines now run on the workflows engine under the hood, and a workflow that notifies about several new messages at once batches them into one notification (\u{201C}+N more\u{201D}) instead of a burst.",
            ]),
        ReleaseNote(
            version: "0.0.36",
            date: "July 2026",
            headline: "Your mail, on autopilot \u{2014} with your hand on the switch",
            changes: [
                "Workflows: tell Vireo \u{201C}when mail matching this search arrives, do this\u{201D} \u{2014} move it to a folder, archive, mark read, flag, tag, mark spam (trains the filter like a click), set a reminder, post a notification, or ping a webhook (Slack, Home Assistant, ntfy\u{2026}). The condition is the same friendly syntax as the search bar, so you can paste it there and see exactly what it matches.",
                "Ask Claude to write one: agents connected through the MCP server can draft, test, and refine workflows \u{2014} but everything an agent creates arrives switched OFF, badged \u{201C}Needs review\u{201D}, and runs only after you read the plain-English summary and enable it in Settings \u{25B8} Workflows.",
                "The preview pane shows what WOULD happen before anything does: live match count, the actual messages, and the concrete plan per message (\u{201C}\u{2192} School \u{B7} webhook hooks.slack.com \u{B7} mark read\u{201D}) \u{2014} updating as you type. One more click applies the workflow to those existing messages, undoable as a single \u{2318}Z.",
                "Nothing leaves your Mac without a yes: a workflow\u{2019}s webhook host must be explicitly authorized when you enable it (HTTPS only, revocable any time in Settings \u{25B8} Workflows), every firing lands in an activity log you can audit, and bulk applies cap their webhook pings so a big backlog can\u{2019}t flood a channel.",
                "Everything a workflow does rides the same rails as your own clicks \u{2014} undo, spam training, the activity trail \u{2014} and a workflow acts on each message at most once, even across relaunches. No retroactive storms: a newly enabled workflow starts from now, and touching the past is always the explicit, previewed choice above.",
                "Fixed a rare crash within seconds of launch: Vireo could scan an account\u{2019}s mail folders at the exact moment the first sync was rearranging them. Folder scanning now always happens off the main path and shrugs off files changing underneath it.",
            ]),
        ReleaseNote(
            version: "0.0.35",
            date: "July 2026",
            headline: "One click means one click",
            changes: [
                "The sidebar\u{2019}s \u{201C}Relaunch to update\u{201D} pill now does exactly what it says: click it and the update downloads, installs, and relaunches \u{2014} no more \u{201C}An update is available\u{201D} dialog re-asking the question the click already answered.",
                "About Vireo now shows the exact build number, and development builds label themselves \u{201C}Development build\u{201D} \u{2014} so when a test copy and the real Vireo are both around, one glance at the About window says which is which.",
                "Housekeeping for testers: crash and hiccup reports from development builds now file to a separate shelf on Vireo\u{2019}s own server, so they can never page anyone like a real user\u{2019}s crash. Reports from installed releases are unchanged.",
            ]),
        ReleaseNote(
            version: "0.0.34",
            date: "July 2026",
            headline: "Tightening the nest",
            changes: [
                "New in Settings \u{25B8} Diagnostics: \u{201C}Check for updates automatically\u{201D}. On by default, and updates still never install without your click \u{2014} but now you can stop Vireo from even asking the update server, if that\u{2019}s your preference. Vireo \u{25B8} Check for Updates\u{2026} always works either way.",
                "Vireo\u{2019}s diagnostics log moved from /tmp \u{2014} where other users of a shared Mac could in principle read it \u{2014} into your own Library/Logs folder, readable by you alone. The old /tmp copy is cleaned up automatically.",
                "The Bayesian spam filter (bogofilter) is now actually bundled inside Vireo.app. It was supposed to be all along \u{2014} without it, spam screening quietly leaned on the AI layer alone unless you happened to have bogofilter installed yourself. Fresh installs get the full local filter out of the box.",
                "The MCP agent server can now require authentication: flip \u{201C}Require authentication\u{201D} in Settings \u{25B8} MCP and Vireo generates a token (kept in your Keychain), refuses connections without it, and includes it in the copy-paste connect command. Off by default \u{2014} the server is already opt-in and local-only \u{2014} but on means no other software on your Mac can quietly drive your mail through it. A Regenerate button invalidates a leaked token instantly.",
                "Settings fixes: the Advanced JSON editor no longer stretches the window when the config holds a long line (it stays put and wraps), and renaming a server now brings its accounts along instead of silently orphaning them.",
                "Reminders got a whole surface: a bell on list rows that have one, a Reminders nest in the sidebar, and a strip in the reader showing when it fires (\u{201C}Reminder in 33 minutes\u{201D}, \u{201C}tomorrow at 4pm\u{201D}) with change/cancel a click away. When a reminder fires, the message comes back unread and the conversation rises to the top of the list until you read it \u{2014} a missed banner can't lose it anymore. And if your Mac dismisses notifications quickly, Vireo now points you (once) at the system setting that makes them stay.",
                "Narrow windows got room to breathe: below a certain width the list's action buttons move up beside the window controls and the search bar keeps the full row \u{2014} nothing bleeds off the edge, nothing pushes down.",
                "Sending is quieter and truer: the \u{201C}sent!\u{201D} toast appears once, with Undo, and simply slips away when the message actually goes \u{2014} no second notification. Also fixed: a stray \u{201C}|\u{201D} in sender names on fresh threads, clearer Account name / Sender name labels in account settings, and clicking a notification while another copy of Vireo is running now just focuses the running one.",
            ]),
        ReleaseNote(
            version: "0.0.33",
            date: "July 2026",
            headline: "Now you\u{2019}ll actually see updates",
            changes: [
                "Fixed the reason update notifications never appeared: Vireo was configured to install updates silently when you quit, which skipped the heads-up entirely \u{2014} so new versions just showed up with no notice. Now, when an update is downloaded and ready, the sidebar shows a \u{201C}Relaunch to update\u{201D} pill just above Settings and waits for you to click it. This is the last update that installs silently; from here on, you\u{2019}re in control of when to relaunch.",
                "Clicking \u{201C}Load all\u{201D} in the list footer now shows \u{201C}Loading all messages\u{2026}\u{201D} with a spinner until the full list is in \u{2014} before, the button just vanished and on a big mailbox it looked like nothing happened.",
                "The \u{201C}how many emails to load\u{201D} setting moved from Advanced to Appearance, where you can actually find it. Enter 0 to always load the whole mailbox.",
            ]),
        ReleaseNote(
            version: "0.0.32",
            date: "July 2026",
            headline: "Deletes that stay deleted",
            changes: [
                "Fixed a loop where a deleted message could get stuck: if its move to Trash never reached the server (a network blip, or another device had already trashed it), Vireo kept retrying it every few seconds \u{2014} which showed up as constant re-syncing and a flickering \u{201C}Performing initial sync\u{201D} screen. Vireo now finishes the job \u{2014} completing the move, or clearing the leftover local copy when the server has already trashed the message \u{2014} so it settles instead of spinning. Your mail was never at risk; this just stops the busywork.",
            ]),
        ReleaseNote(
            version: "0.0.31",
            date: "July 2026",
            headline: "A fresh set of keys",
            changes: [
                "Under the hood: Vireo now ships with an updated Google sign-in configuration. If you use a Gmail account and it stops syncing or asks you to sign in again after this update, that\u{2019}s expected \u{2014} just reconnect it in Settings \u{25B8} Accounts \u{25B8} your account \u{25B8} \u{201C}Sign in with Google.\u{201D} It\u{2019}s a one-time reconnect tied to the new configuration; nothing else changes, and app-password accounts are unaffected.",
            ]),
        ReleaseNote(
            version: "0.0.30",
            date: "July 2026",
            headline: "The nest tells you it\u{2019}s time",
            changes: [
                "You\u{2019}ll know when there\u{2019}s an update. Vireo has been quietly updating itself for months, but nothing ever told you \u{2014} so a fix could sit downloaded and waiting for days. Now, the moment a new version is ready, a small \u{201C}Relaunch to update\u{201D} pill appears just above Settings in the sidebar. Click it to install and relaunch; it stays put until you do, and a tap of the \u{2715} tucks it away until the next update.",
            ]),
        ReleaseNote(
            version: "0.0.29",
            date: "July 2026",
            headline: "One bird, one nest",
            changes: [
                "Only one copy of Vireo can use your mail at a time. Running two copies at once (say, the installed app and a test build) silently corrupted sync state \u{2014} messages could vanish here while staying unread on your phone. A second copy now explains itself and quits instead of doing damage.",
                "Deletes complete everywhere, guaranteed: if the server was unreachable at the exact moment you deleted something, the message could disappear from Vireo but sit unread on every other device forever. Each sync now finishes any delete the server missed \u{2014} the last direction of the self-healing that already covered spam, not-spam, and undo.",
                "Nests no longer show your own sent mail: your outbound messages matched nest searches constantly (you are, after all, a known human). Sent mail now appears in a nest only when someone replies \u{2014} the conversation surfaces through their message. Name a folder explicitly in the nest\u{2019}s query to override.",
            ]),
        ReleaseNote(
            version: "0.0.28",
            date: "July 2026",
            headline: "Quick as a vireo",
            changes: [
                "Everything is faster. The whole mail-operation pipeline was rebuilt: clicks never wait on the network, rapid triage batches into a single server conversation and one sync (instead of one per click), background work always yields to what you\u{2019}re doing, and message rendering is pre-built off the main thread. Arrow-key navigation and delete are instant again \u{2014} and a built-in watchdog now catches any future stall before you have to report it.",
                "Undo is trustworthy now: undoing a delete brings the message back in the exact read state it had (read mail no longer returns as unread), undo works even seconds after a delete while syncs are mid-flight, and a delete\u{2011}then\u{2011}undo that never needed the server never touches it.",
                "Phantom unread counts are gone: a rescued or restored message could get stranded in a server Trash or Spam folder and haunt a nest\u{2019}s badge forever. Vireo now self-heals every direction of that (spam, not-spam, and undone deletes) \u{2014} and nests exclude Trash and Spam folders entirely unless your query names a folder explicitly.",
                "Spell check while you write: misspelled words get the red underline with right-click suggestions. Vireo never auto-rewrites what you typed.",
                "Sending is calmer: the toast simply says your message was sent, with a quiet Undo available for a few seconds \u{2014} no countdown clock.",
                "Paste an address and hit Send \u{2014} it sends. A typed-but-not-confirmed recipient counts, and \u{201C}no recipients\u{201D} complaints now appear instantly while the composer is still open, never after it closed.",
                "The assistant no longer summarizes mail you wrote \u{2014} asked to summarize your own outbound question, the model would sometimes answer it with invented details instead.",
                "For debugging volunteers: Settings \u{25B8} Advanced \u{25B8} Invasive diagnostics adds rich context to stall reports (it can include subject lines, so it\u{2019}s off unless you turn it on \u{2014} and it only matters if crash reporting is on too).",
            ]),
        ReleaseNote(
            version: "0.0.27",
            date: "July 2026",
            headline: "Tell us what happened",
            changes: [
                "Found a bug? Help \u{25B8} \u{201C}Report an Issue\u{2026}\u{201D} now opens a proper form instead of bouncing you to your email app: describe the problem and send it straight to Vireo\u{2019}s own server \u{2014} never a third party. Add your email if you\u{2019}d like a reply, or send anonymously.",
                "You choose what rides along: a switch in the form shows the exact diagnostic facts it would attach \u{2014} your Vireo version, macOS version, and Mac model \u{2014} and nothing is sent without your say-so. Your mail is never included, ever.",
                "If Vireo crashes, the next launch can ask what you were doing right before \u{2014} your note gets attached to that exact crash report, where it\u{2019}s often the missing clue. Only offered if you\u{2019}ve turned crash reporting on, and only your note and optional email are added.",
                "\u{201C}Not spam\u{201D} sticks now, everywhere: rescuing a message while your mail server was briefly unreachable could leave it stranded in the server\u{2019}s Spam folder \u{2014} gone from your inbox on every device, with no retry. Each sync now finds stranded rescues and finishes the move back to your inbox, completing the fix that 0.0.26 shipped for the spam direction.",
            ]),
        ReleaseNote(
            version: "0.0.26",
            date: "July 2026",
            headline: "Every link is a link",
            changes: [
                "Web addresses typed as plain text are clickable now: when someone writes out https://example.com \u{2014} or just www.example.com, or an email address \u{2014} without making it a real link, the reader turns it into one. Works in plain-text mail and in HTML mail where the sender typed the address out; real links are left exactly as they were.",
                "Marking spam sticks now, everywhere: if your mail server was briefly unreachable at the exact moment you filed something as spam, the move could silently never reach the server \u{2014} the message vanished from Vireo but kept showing in your inbox on your phone. Connections now fail fast instead of hanging forever, every failure is logged, and each sync re-checks for any spam filing that didn't make it to the server and completes it.",
                "AI features are properly dormant until you connect a model server: with nothing configured you'll see no AI buttons, summaries, or badges anywhere \u{2014} and Vireo makes zero network calls to any AI endpoint. Everything else works with no AI setup at all. The Assistant panel explains how to connect one (optional, local, never a third party) and jumps you straight to the right Settings pane.",
                "Settings has a new Appearance pane: pick Light, Dark, or follow the system \u{2014} and the Text size control moved there from Advanced, where it was hiding.",
                "The setup wizard tells the truth about a stumble: if your very first sync fails, the final screen now says so \u{2014} with the actual error and where to fix it \u{2014} instead of claiming your inbox is ready.",
                "A failed sync is easier to deal with: the status line at the bottom of the list shows the full error on hover and grew a one-click Retry.",
                "Help \u{25B8} \u{201C}Setup Assistant\u{2026}\u{201D} is now \u{201C}Setup Wizard\u{2026}\u{201D} \u{2014} it kept getting mistaken for the AI assistant.",
            ]),
        ReleaseNote(
            version: "0.0.25",
            date: "July 2026",
            headline: "Catch the bird when it stumbles",
            changes: [
                "Optional crash reporting: the setup assistant now offers it, or turn it on anytime in Settings \u{25B8} Diagnostics. A crash sends Vireo a technical report \u{2014} the stack trace plus your Vireo and macOS versions \u{2014} to Vireo\u{2019}s own self-hosted server, so real-world bugs get found and fixed. It\u{2019}s off by default and no third party is ever involved.",
                "Your mail is never in a report: no addresses, subjects, message bodies, account names, or passwords \u{2014} nothing that could identify you. Turn it off and nothing more is sent, ever.",
                "\u{201C}Check for Updates\u{2026}\u{201D} tells the truth now: right after launch, while Vireo is quietly checking on its own, the menu reads \u{201C}Checking for Updates\u{2026}\u{201D} instead of sitting greyed out as if it were broken.",
                "The What\u{2019}s New window only appears for a genuinely newer release now \u{2014} it no longer re-shows notes you\u{2019}ve already read, and a fresh install starts clean instead of greeting you with them.",
                "Settings has a proper sidebar: the row of tabs across the top had grown too wide and clipped off the edge when you shrank the window. Now there\u{2019}s a grouped sidebar down the left (Mail, Composing, Filtering, and so on) with a resizable pane beside it \u{2014} it stays tidy at any window size.",
            ]),
        ReleaseNote(
            version: "0.0.24",
            date: "July 2026",
            headline: "Sign it, print it, save it, shrink it",
            changes: [
                "Signatures, done properly: Settings \u{25B8} Signatures is a signature library \u{2014} named signatures on the left, and the full compose editor on the right (bold, lists, links, code, markdown shortcuts). Assign one per account; it lands below your text on new messages and above the quote on replies and forwards.",
                "Print is here: \u{2318}P prints the message you're reading, fit to the page \u{2014} including a single message picked out of a longer conversation.",
                "Save any message as a file: File \u{25B8} Save As\u{2026} (\u{21E7}\u{2318}S, or right-click a message) exports a raw .eml that opens in Apple Mail or archives anywhere. Byte-for-byte the original.",
                "Forwarding finally carries the attachments \u{2014} they appear in the composer as chips, exactly as if you'd attached them yourself.",
                "Small screens are first-class now: the search bar compresses instead of clipping off the edge, its extra buttons fold into one menu when the column gets narrow, the filter pills switch to icons on one tidy row, and the window has a sensible minimum size.",
                "Pick your reading size: Settings \u{25B8} Advanced \u{25B8} Text size (Small / Default / Large) rescales the message list and the reader together.",
                "Writing a signature no longer lags per keystroke, and a signature edit can't be lost by quitting fast \u{2014} plus assorted under-the-hood test infrastructure so regressions get caught before you ever see them.",
            ]
        ),
        ReleaseNote(
            version: "0.0.23",
            date: "July 2026",
            headline: "The bird stops flapping",
            changes: [
                "Typing is typing again: each keystroke used to re-render the entire window before the character even appeared. The live search text now updates only the search bar and its dropdown \u{2014} everything else stays put.",
                "The list stopped churning under your search: it holds steady while you're mid-word in a from:/to:/before: filter and updates once, when the term completes or you pause \u{2014} instead of re-running the whole query on a half-typed name.",
                "Suggestion counts wait for a typing pause, and a superseded lookup is now actually cancelled \u{2014} fast typing used to stack dozens of abandoned index queries behind you.",
                "The big one: Vireo was re-deriving your entire contact list from the whole mail index after EVERY sync \u{2014} about a minute of heavy index churn, every five minutes, forever. It now refreshes contacts incrementally from just the new mail (milliseconds) with a full pass at most once a day. If clicks, triage, or search have ever felt mysteriously heavy, this was most of it.",
                "Background classification passes are politer (the whole-history re-screen runs at most every few hours) \u{2014} and when a long pass IS running, the list footer now says so (\u{201C}Updating contacts\u{2026}\u{201D}, \u{201C}Screening senders\u{2026}\u{201D}), so crunching reads as temporary, not broken.",
                "A pile of invisible redraws are gone: the list no longer rebuilds when a refresh returns identical results, unread badges only announce themselves when a number actually changed, and the summary spinner stopped repainting the window per message.",
            ]),
        ReleaseNote(
            version: "0.0.22",
            date: "July 2026",
            headline: "Whistle the bird back",
            changes: [
                "Undo Send: the composer closes the moment you hit Send, but the mail waits ten seconds before it actually leaves \u{2014} a \u{201C}Sending in 9s \u{2014} Undo\u{201D} capsule counts it down at the bottom of the window. Click Undo (or \u{2318}Z) and the composer reopens with everything exactly as you left it.",
                "The hold is quit-proof and crash-proof: quitting Vireo mid-countdown sends the mail on the way out, and a crash brings the message back as a draft pill instead of losing it. If a send fails after the composer is gone, it reopens with the error \u{2014} nothing vanishes silently.",
                "Sign in with Google, for real: Gmail accounts can now authenticate with OAuth end to end \u{2014} including sync. Vireo ships its own SASL XOAUTH2 plugin so the sync engine can speak Google's token auth (the system's plugin directory is sealed by macOS; we bring our own). New Gmail accounts default to it \u{2014} no more app-password scavenger hunt.",
                "Existing accounts can switch: edit the account, flip Sign-in method to Sign in with Google, approve in your browser, save. Your browser does the consent; Vireo never sees your password.",
                "Starring a conversation now flags just that conversation's newest message (the Gmail model) instead of every message in the thread \u{2014} unstarring still clears the whole thread.",
            ]),
        ReleaseNote(
            version: "0.0.21",
            date: "July 2026",
            headline: "The nest knows your rhythms",
            changes: [
                "Notification pipelines: any search can carry a bell now, not just a Nest. Settings \u{203A} Notifications \u{203A} Pipelines takes a query in Vireo's search syntax and posts a banner when new mail matches \u{2014} with per-rule delivery: Time Sensitive breaks through Focus, Quiet files silently into Notification Center. Three one-click starters: banners for People only, and quiet paper trails for Newsletters and Strangers.",
                "Notifications grew buttons: a snoozed conversation's wake banner offers Snooze 1 Hour and Archive; Nest and pipeline alerts offer Mark as Read. Triage without opening the window.",
                "Screening takes correction now: right-click any message \u{2192} Treat Sender as Automated / as a Person. Your verdict beats the header heuristics \u{2014} the self-hosted poll tool that reads like a person, the friend whose mail rides a newsletter platform \u{2014} and that sender's history re-screens on the spot. Manage the list in Settings \u{203A} Spam.",
                "Drag and drop went modern, everywhere: rows spring apart to open a dashed slot where the item will land \u{2014} no more insertion line \u{2014} and now everything rearranges: Nests, account groups, smart mailboxes, and the ACCOUNTS / FOLDERS / NESTS sections themselves. Dropping onto an item's own position does nothing, as it should.",
                "Your reply appears in the conversation the moment you hit Send \u{2014} no more waiting for a sync to bring it back from the server.",
                "Two names per account, finally distinct: Display name is what YOU see in the sidebar; the new Send-as name is what recipients see. Little \u{2753} dots on both fields explain which is which.",
                "Your folder list matches your other mail clients now, continuously: Vireo follows the server's IMAP subscriptions after every sync \u{2014} and hiding a custom folder in Vireo unsubscribes it on the server, so it disappears there too.",
                "The Unread / Flagged / Attachments filters now search your whole mailbox instead of just the loaded rows \u{2014} an Unread view used to silently drop older unread mail. Badges count conversations (what you actually see), and an empty filtered view says which filter is hiding things, with one-click Clear.",
                "Summaries got honest: quoted reply history is stripped before summarizing, and a message's one-line summary now describes ONLY that message \u{2014} no more a neighbor's phone number attributed to the wrong person. The reader's conversation summary still reads the whole thread.",
                "Summaries follow your eyes: expanding a thread quietly fills in its newest unsummarized replies, and the sparkles button above the list summarizes THIS view \u{2014} a Nest, Snoozed, a search \u{2014} not just the inbox.",
                "Snoozed mail hides from your views, not from you: a deliberate search finds it (like Gmail). Bcc, at last \u{2014} in compose, mailto: links, and agent drafts; delivered blind, as Bcc should be.",
                "Launch is calmer: the splash sits on the app's own background (no purple jump-cut), the bird draws itself in the brand accent, and the search box can't swallow keystrokes before the app is ready.",
                "A pile of paper cuts: the phantom \u{201C}Back in your inbox\u{201D} banner at launch is gone for good; expanded threads pick up new replies and clear their unread dots instantly; widening the assistant drawer squeezes the reader, not the sidebar; the logs pane shows (and can pause) its live tail \u{2014} and now records summary calls too; the screener finishes instead of re-reading the same few hundred malformed messages forever.",
            ]),
        ReleaseNote(
            version: "0.0.20",
            date: "July 2026",
            headline: "People first, and the nest wakes you",
            changes: [
                "is:human \u{2014} search for mail from actual people: no bulk-mail machinery in the headers AND a sender you've actually corresponded with (your sent mail, your Contacts). No AI, nothing leaves your Mac. is:automated finds the machinery; is:stranger finds the human-shaped rest \u{2014} cold outreach and the junk that beat your filters. Your whole mailbox is classified in the background.",
                "Snooze a conversation from the right-click menu or the reader's clock: it leaves your inbox and comes back at the time you chose \u{2014} 30 minutes, 1 hour, this evening, tomorrow morning, or any date and time you pick \u{2014} with a notification, and only the message you snoozed returns unread. A Snoozed mailbox appears in the sidebar while anything is sleeping, with Wake Now on the right-click.",
                "Remind Me pings you about a message at the time you pick without moving anything \u{2014} click the notification and Vireo opens the conversation.",
                "Nests can notify: flip on Notifications in a Nest's right-click menu and new mail matching it posts a system banner. \u{201C}Tell me when the school writes\u{201D} is now a saved search with a bell.",
                "Settings \u{203A} Notifications is the one place to see everything that can ping you: pending snoozes and reminders (with Wake Now / Cancel), every Nest's notification switch, and your system permission.",
                "Agents can connect to Vireo: an opt-in MCP server (Settings \u{203A} MCP, local-only) lets Claude and friends search your mail in Vireo's own syntax, read threads, triage \u{2014} undoable, and it trains your filters like hand-filing \u{2014} and open drafts. Sending always stays yours.",
                "AI summaries grew up: every message gets the metadata pass now \u{2014} including people you trust (they still skip the spam scan). Summaries understand threads (\u{201C}Re: dinner\u{201D} knows what dinner), show on sub-messages in expanded threads, and the reader displays the conversation's summary with one-click re-summarize \u{2014} opening an unsummarized thread quietly fills it in.",
                "Right-click works the same everywhere now: messages inside a conversation get the full triage menu (reply, flag, snooze, move, spam, trash), and the menu-bar Message menu gained Snooze, Remind Me, Archive, and Trash.",
                "Settings got a visual pass: every tab now speaks the same grouped-card language \u{2014} Accounts, Servers, Folders, and Groups match the rest instead of looking hand-rolled.",
                "When a search matches nothing, Vireo now tells you which filter is costing you results \u{2014} \u{201C}remove from:acme \u{2192} 132 matches\u{201D} \u{2014} one click to drop it.",
                "Backspace in an empty search field selects the last chip, and a second press deletes it \u{2014} the same two-step as compose's recipient pills.",
                "Nests can be scoped Inbox Only (right-click): the list, the unread badge, and Mark All as Read all follow.",
            ]),
        ReleaseNote(
            version: "0.0.19",
            date: "July 2026",
            headline: "Feather your nest",
            changes: [
                "Give any Nest, account, or group its own icon and color: right-click \u{2192} Change Icon\u{2026} opens a picker with 170 icons in ten categories and a small brand palette. Search it in plain words \u{2014} \u{201C}puppy\u{201D} finds the dog, \u{201C}money\u{201D} finds the banknote.",
                "The sidebar's selection highlight is now a quiet grey instead of solid violet, so your icon colors (and the unread badge) stay visible on the row you're reading.",
                "The Query Workbench: click {} and the reading pane becomes a full-height editor for your search \u{2014} multi-line query text, a live match count, and a syntax cheatsheet. The message list updates beside you as you type; click any message (or press Esc) to slip back to reading.",
                "The workbench checks your syntax as you type and tells you what the search engine actually objected to \u{2014} no more silently empty results from a missing parenthesis.",
                "The calendar for before:/after: dates is a full-width month grid now, not a postage stamp \u{2014} with hover highlights and proper month paging.",
                "Saving changes to a Nest now lives behind the standard save icon, which glows in the brand accent while you have unsaved changes.",
                "\u{2318}Z works everywhere it should: typing in the Query Workbench undoes text, everywhere else it still undoes your last mailbox action.",
            ]),
        ReleaseNote(
            version: "0.0.18",
            date: "July 2026",
            headline: "Search grows up, and builds a Nest",
            changes: [
                "Search speaks your language now: bare words match as you type (\u{201C}sunfly\u{201D} finds sunflycargo.cn), from:*domain.com means \u{201C}contains\u{201D}, minus excludes (-from:x), is:unread, has:attachment, before:/after: dates, and from:(a OR b) groups \u{2014} all translated onto the search engine for you.",
                "The search field completes as you type, with live result counts on every row: your contacts under from:, whole domains rolled up with the people at them beneath (\u{201C}everyone at this domain \u{00B7} 314\u{201D}), tags, and date presets with a real calendar for before:/after:.",
                "Filters become chips: pick a suggestion or finish typing a term and it turns into a pill. Chips on the same field combine with a click-to-flip or/and, click any chip to invert it into an exclusion, and the {} button flips the whole thing into editable query text and back.",
                "Nests: save any search to the sidebar and it lives there like a mailbox \u{2014} unread badge, bird icon, and it always searches all your accounts. Select one to see (and edit) exactly what it filters; Save updates it, Save As forks it.",
                "is:newsletter finds mailing-list mail automatically, learned from the unsubscribe headers of things you actually receive \u{2014} \u{201C}newsletters from the school\u{201D} is now a two-chip query.",
                "Right-click a message or a sender name to include or exclude that sender \u{2014} or their whole domain \u{2014} from your current search.",
                "Sidebar sections (Accounts, Folders, Nests) now collapse, and your selected mailbox \u{2014} nest included \u{2014} survives a relaunch.",
                "The spam assistant now reads large messages correctly instead of judging them by their subject line alone \u{2014} oversized junk no longer slips through.",
            ]),
        ReleaseNote(
            version: "0.0.17",
            date: "July 2026",
            headline: "A guided first flight",
            changes: [
                "New setup assistant: a fresh install now walks you from launch to a syncing inbox \u{2014} add your account (with step-by-step Gmail app-password guidance), optionally enable the local AI, and start flying. Re-run it anytime from Help \u{203A} Setup Assistant.",
                "Vireo can be your default email app: the setup assistant offers it, and from then on mailto: links anywhere on your Mac open a pre-filled Vireo message.",
                "Smarter spam judgment: the assistant now checks whether a sender\u{2019}s address actually belongs to the company the message claims to be from. Real receipts and order confirmations from a company\u{2019}s own domain stop getting flagged \u{2014} while look-alike domains and free-mail impersonators still do.",
                "Fixed: a sender you marked \u{201C}Not Spam\u{201D} could show \u{201C}OK\u{201D} in the message list but \u{201C}Trusted\u{201D} in the assistant panel. The list now agrees with the panel \u{2014} instantly, everywhere.",
            ]),
        ReleaseNote(
            version: "0.0.16",
            date: "July 2026",
            headline: "A proper hello, and a quieter engine",
            changes: [
                "Vireo now opens with an animated launch screen \u{2014} the icon\u{2019}s bird draws itself on while your mailbox loads, and the window appears fully ready instead of assembling in front of you.",
                "Background syncs got dramatically cheaper for the interface: a sync that finds no new mail no longer causes any refresh work at all, and the assistant\u{2019}s reviews no longer reload the message list just to update badges.",
                "Sync progress updates now repaint only the little status footer instead of nudging every pane of the window \u{2014} scrolling and clicking stay perfectly smooth while a big sync runs.",
                "The \u{201C}performing initial sync\u{201D} screen now features the same animated bird, so a long first sync has a pulse.",
            ]),
        ReleaseNote(
            version: "0.0.15",
            date: "July 2026",
            headline: "Trustworthy sending, real lists, and reply from the keyboard",
            changes: [
                "Fixed: a message you sent could show up in Vireo missing paragraphs \u{2014} you were seeing a stale autosaved draft impersonating the sent mail. Drafts now clean up after themselves, and anything that IS a draft wears a Draft badge in the conversation.",
                "Fixed: drafts saved across a relaunch lost their formatting \u{2014} quotes, code blocks, and lists came back flattened (and could send that way). Drafts now restore exactly as you left them.",
                "Lists in the composer got a full overhaul: type \u{201C}1. \u{201D} or \u{201C}- \u{201D} to start one, Enter continues it, inserting an item renumbers the rest, Tab makes a sub-list and Shift-Tab (or Backspace) backs out \u{2014} and they send as proper nested lists.",
                "Replying now bumps the conversation to the top of your inbox, the way Gmail does \u{2014} it no longer sits buried under newer newsletters.",
                "Fixed: marking several messages as spam while a sync was running could silently lose some of them (they vanished, came back, then vanished again). Mail actions now always land, even mid-sync.",
                "\u{2318}K\u{2019}s link field now takes the keyboard immediately \u{2014} \u{2318}V pastes your URL into it, not into the search box.",
                "New Message menu: reply to the selected conversation with \u{2318}R (Reply All: \u{21E7}\u{2318}R). \u{2318}N starts a new message, as always.",
            ]),
        ReleaseNote(
            version: "0.0.14",
            date: "July 2026",
            headline: "Triage keeps you moving, and smarter undo",
            changes: [
                "After you delete, archive, or move a message to spam, Vireo now advances to the next message automatically \u{2014} both the list and the reader \u{2014} so you can clear your inbox without reaching back for the next one.",
                "\u{2318}Z now does the right thing while you\u{2019}re writing: it undoes and redoes your edits in the composer, and falls back to undoing mail actions everywhere else.",
            ]),
        ReleaseNote(
            version: "0.0.13",
            date: "June 2026",
            headline: "Automatic updates, and quieter syncs",
            changes: [
                "Vireo now checks for updates automatically in the background \u{2014} you no longer have to reach for \u{201C}Check for Updates\u{2026}\u{201D} in the menu.",
                "Quieter syncing: the progress count only shows for a substantial sync (like a first pull). Routine background activity \u{2014} a stray spam or trash message arriving \u{2014} no longer flashes \u{201C}Synced 1/1.\u{201D}",
            ]),
        ReleaseNote(
            version: "0.0.12",
            date: "June 2026",
            headline: "Fresh installs index your mail, and logs are always reachable",
            changes: [
                "Fixed: on a clean install, downloaded messages were never indexed \u{2014} so the mailbox stayed empty and stuck on \u{201C}Performing initial sync.\u{201D} Vireo now builds its search index on first run, and your mail appears as it syncs.",
                "The inspector panel \u{2014} Logs, Subscriptions, and AI setup \u{2014} is now always reachable from the reader toolbar, even before you enable the AI assistant.",
                "The AI assistant no longer comes pointed at a preset server; enable it and enter your own Ollama server under Settings \u{203A} Assistant.",
            ]),
        ReleaseNote(
            version: "0.0.11",
            date: "June 2026",
            headline: "TLS certificate fix for custom mail servers",
            changes: [
                "Fixed: connecting to some IMAP servers failed with an SSL error (\u{201C}unable to get local issuer certificate\u{201D}). Vireo now verifies server certificates against your Mac\u{2019}s trust store, so custom/self-hosted mail servers connect properly.",
                "The in-app log viewer now works in released builds, so sync and connection problems are easy to diagnose.",
            ]),
        ReleaseNote(
            version: "0.0.10",
            date: "June 2026",
            headline: "Clean-install fixes",
            changes: [
                "Fixed: a fresh install could fail to sync with \u{201C}mbsync not found\u{201D} \u{2014} Vireo now finds its bundled sync engine correctly, so mail syncs out of the box with nothing to install.",
                "A fresh install no longer starts with a pre-configured account \u{2014} you begin by adding your own under Settings.",
            ]),
        ReleaseNote(
            version: "0.0.9",
            date: "June 2026",
            headline: "Trusted senders & message summaries",
            changes: [
                "Trusted senders: mail from your Contacts, people you\u{2019}ve emailed, and anyone you mark \u{201C}Not Spam\u{201D} is never flagged as spam \u{2014} and never sent to the AI. Manage the list under Settings \u{203A} Spam.",
                "A blue \u{201C}Trusted\u{201D} badge marks mail from senders you trust, so you can tell at a glance why it was left alone.",
                "One-line message summaries (optional): an at-a-glance preview under each message in the list, so you can triage without opening. Turn it on under Settings \u{203A} Assistant \u{2014} and you can even use a lighter, faster model just for summaries while a smarter one catches spam.",
                "\u{201C}Summarize recent\u{201D} fills summaries onto your latest mail on demand.",
                "Retry now shows a spinner while it works, and the assistant panel is easier to read and can expand much wider for reading logs.",
                "Fixes: the reader no longer jumps when a message opens, and resizing the assistant panel is smooth again.",
            ]),
        ReleaseNote(
            version: "0.0.8",
            date: "June 2026",
            headline: "A richer composer, and a tidier mailbox",
            changes: [
                "Slash commands: type \u{201C}/\u{201D} at the start of a line for headings, lists, quotes, and code blocks \u{2014} no reaching for the toolbar.",
                "Press \u{2318}K to turn selected text into a link (now in Vireo\u{2019}s brand color), or drop one in right where you\u{2019}re typing.",
                "Real multi-line code blocks and clearer, bar-marked block quotes.",
                "Natural typing: a single Return is a line break, a blank line separates paragraphs, and \u{21E7}Return adds a soft line inside any block. Headings and quotes fall back to body text.",
                "Mark All as Read right from the sidebar \u{2014} and bulk mark-read that reliably handles thousands of messages at once.",
                "The assistant now shows an Error badge when it couldn\u{2019}t reach the model, with a one-click Retry.",
                "A What\u{2019}s New window (hello!) and a Help menu that actually helps.",
            ]),
        ReleaseNote(
            version: "0.0.7",
            date: "June 2026",
            headline: "Dark mode & a fresh coat of paint",
            changes: [
                "The Reader now follows your system appearance — a true dark mode that keeps messages legible while respecting each sender's own colors.",
                "A new Vireo brand palette runs through accents, buttons, selection, and triage controls.",
                "Quieter, more consistent compose and reading controls throughout.",
            ]),
        ReleaseNote(
            version: "0.0.6",
            date: "June 2026",
            headline: "Hello, Vireo",
            changes: [
                "PureMail is now Vireo — same minimalist client, new name.",
                "First public beta, with automatic background updates.",
            ]),
    ]

    /// The running build's marketing version (CFBundleShortVersionString).
    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    /// The note matching the running build, if one exists.
    static var current: ReleaseNote? { all.first { $0.version == appVersion } }
}
