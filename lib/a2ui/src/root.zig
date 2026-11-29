//! A2UI — standalone catalog, validation, and JSON utilities.
//!
//! This module is a pure data→validation pipeline with no dependency on
//! franky's session, SSE, or agent infrastructure. The LLM is one possible
//! producer of A2UI messages; this module validates them regardless of source.
//!
//! Spec: https://a2ui.org/specification/v1.0-a2ui/

const std = @import("std");

pub const limits = @import("limits.zig");
pub const validation = @import("validation.zig");
pub const catalog = @import("catalog.zig");
pub const graph = @import("graph.zig");
pub const table = @import("table.zig");
pub const json_util = @import("json_util.zig");

// Re-export the most commonly used functions at the top level.
pub const validateComponents = catalog.validateComponents;
pub const validateTableData = table.validateTableData;
pub const validateGraph = graph.validateGraph;
pub const deepCopy = json_util.deepCopy;
pub const freeCopy = json_util.freeCopy;
pub const mergeJson = json_util.mergeJson;
pub const pointerAppendString = json_util.pointerAppendString;
pub const known_components = catalog.known_components;
pub const validBoundPointer = validation.validBoundPointer;
pub const validEditableBinding = validation.validEditableBinding;
pub const validSingleBinding = validation.validSingleBinding;
pub const validateDynamicString = validation.validateDynamicString;
