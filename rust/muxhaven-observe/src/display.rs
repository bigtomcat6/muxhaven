use unicode_general_category::{GeneralCategory, get_general_category};
use unicode_segmentation::UnicodeSegmentation;

/// Matches `SSHObservationWire.displayText`: drop control/format scalars, then
/// cap at the given number of extended grapheme clusters, not bytes.
pub fn display_text(raw: &str, limit: usize) -> String {
    let filtered: String = raw
        .chars()
        .filter(|character| {
            !matches!(
                get_general_category(*character),
                GeneralCategory::Control | GeneralCategory::Format
            )
        })
        .collect();
    filtered.graphemes(true).take(limit).collect()
}

/// Fixed adapter text, trimmed like `SSHObservationFailure.init`.
pub fn failure_detail(raw: &str) -> Option<String> {
    let cleaned = display_text(raw, crate::ssh_wire::MAX_FAILURE_DETAIL_LENGTH)
        .trim()
        .to_string();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned)
    }
}
