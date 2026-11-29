//! Resource limits for A2UI validation. Centralized so both the validator
//! and consumers can reference the same bounds.

pub const max_components: usize = 512;
pub const max_component_depth: usize = 32;
pub const max_child_refs: usize = 512;
pub const max_binding_path: usize = 512;
pub const max_dynamic_string: usize = 16384;
pub const max_badge_label: usize = 128;
pub const max_alert_text: usize = 512;
pub const max_table_text: usize = 512;
pub const max_table_rows: usize = 100;
pub const max_table_columns: usize = 12;
