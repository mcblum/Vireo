import Foundation

/// When a workflow may CREATE the folder/label it is filing into (0.0.74).
///
/// Before subfolders existed this was a flat ban: `.move` refused to
/// auto-create any name containing "/". Nesting is now a first-class thing a
/// user can legitimately ask for ("file it in Work/Clients"), so the rule is
/// re-stated around the real risk, which was never depth — it was **who chose
/// the name**.
///
/// - A **static, author-written** name is a deliberate instruction. It may
///   create at any depth: the user typed it into the workflow editor.
/// - A **templated** name can come from an llm output, and a hallucinated
///   "Q3/Clients/Acme" would conjure a whole folder tree on the server that
///   nobody asked for. Templated names may therefore only create at TOP LEVEL,
///   where the blast radius is one stray folder. (`WorkflowLLM.routingProblem`
///   is the other half of this: a templated target referencing an llm output
///   must name a `oneOf` choice field, so the model picks from a fixed list
///   rather than inventing.)
///
/// Pure, so the truth table is unit-testable.
enum WorkflowFolderPolicy {

    static func autoCreateAllowed(name: String, wasTemplated: Bool) -> Bool {
        guard let path = FolderStore.validatedFolderPath(name) else { return false }
        return wasTemplated ? !path.contains("/") : true
    }

    /// Why a resolve-or-create failed, in the run's own receipt language.
    /// Receipts have to tell the truth about WHICH rule stopped it, or the
    /// author cannot tell "typo" from "policy".
    static func refusal(verb: String, name: String, wasTemplated: Bool) -> String {
        guard FolderStore.validatedFolderPath(name) != nil else {
            return "\(verb): “\(name)” isn't a usable folder name"
        }
        if wasTemplated && name.contains("/") {
            return "\(verb): won't create the nested folder “\(name)” from a template "
                 + "— name it in the workflow, or use a top-level folder"
        }
        return "\(verb): couldn't find or create folder “\(name)” for this account"
    }
}
