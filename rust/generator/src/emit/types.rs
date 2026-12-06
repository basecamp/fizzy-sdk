//! `types.rs`: one Rust type per schema.

use std::fmt::Write;

use crate::emit::{HEADER, doc_comment};
use crate::model::{FieldType, Model, Schema, Shape};
use crate::naming::{field_ident, variant_name};

/// Renders every schema.
pub fn render(model: &Model) -> String {
    let mut out = String::from(HEADER);
    out.push_str("use std::collections::BTreeMap;\n\n");
    out.push_str("use serde::{Deserialize, Serialize};\n\n");
    out.push_str("use crate::types::{DateTime, SensitiveString};\n\n");
    for schema in &model.schemas {
        render_schema(&mut out, schema);
    }
    out
}

fn render_schema(out: &mut String, schema: &Schema) {
    match &schema.shape {
        Shape::Enum(values) => render_enum(out, schema, values),
        Shape::Alias(kind) => {
            out.push_str(&doc_comment(
                &format!("`{}`, as the model names it.", schema.name),
                "",
            ));
            let _ = writeln!(
                out,
                "pub type {} = {};\n",
                schema.name,
                rust_type(kind, false)
            );
        }
        Shape::Struct(shape) => {
            let doc = if schema.constructible {
                format!(
                    "`{}`. Built by hand, so it derives `Default` and takes `..Default::default()`.",
                    schema.name
                )
            } else {
                format!(
                    "`{}`, as Fizzy sends it. Read-only, so a field added later is not a breaking change.",
                    schema.name
                )
            };
            out.push_str(&doc_comment(&doc, ""));
            out.push_str("#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]\n");
            if !schema.constructible {
                out.push_str("#[non_exhaustive]\n");
            }
            let _ = writeln!(out, "pub struct {} {{", schema.name);
            for field in &shape.fields {
                out.push_str(&doc_comment(&format!("`{}`.", field.wire_name), "    "));
                let ident = field_ident(&field.wire_name);
                if ident.trim_start_matches("r#") != field.wire_name {
                    let _ = writeln!(out, "    #[serde(rename = \"{}\")]", field.wire_name);
                }
                let kind = rust_type(&field.kind, field.recursive);
                // A required field the server leaves out — or blanks with null — reads as
                // its zero value rather than failing the whole response, the way Go's
                // encoding/json reads it. A moment has no zero value worth having, so a
                // timestamp carries no default and a response missing one fails.
                if field.required {
                    match required_default(&field.kind) {
                        RequiredDefault::NullOrMissing => out.push_str("    #[serde(default, deserialize_with = \"crate::types::null_as_default::deserialize\")]\n"),
                        RequiredDefault::Missing => out.push_str("    #[serde(default)]\n"),
                        RequiredDefault::None => {}
                    }
                    let _ = writeln!(out, "    pub {ident}: {kind},");
                } else {
                    out.push_str(
                        "    #[serde(default, skip_serializing_if = \"Option::is_none\")]\n",
                    );
                    let _ = writeln!(out, "    pub {ident}: Option<{kind}>,");
                }
            }
            out.push_str("}\n\n");
        }
    }
}

/// How far a required field's absence is forgiven.
enum RequiredDefault {
    /// The type has a zero value, so both a missing field and an explicit `null` land on it.
    NullOrMissing,
    /// A missing field lands on the type's default; a `null` still fails.
    Missing,
    /// Neither is forgiven.
    None,
}

fn required_default(kind: &FieldType) -> RequiredDefault {
    match kind {
        FieldType::String
        | FieldType::SensitiveString
        | FieldType::Bool
        | FieldType::Int32
        | FieldType::Int64
        | FieldType::List(_)
        | FieldType::Map(_)
        | FieldType::Enum(_) => RequiredDefault::NullOrMissing,
        FieldType::DateTime => RequiredDefault::None,
        FieldType::Json | FieldType::Named(_) => RequiredDefault::Missing,
    }
}

/// The Rust spelling of a field type.
pub fn rust_type(kind: &FieldType, recursive: bool) -> String {
    match kind {
        FieldType::String => "String".into(),
        FieldType::SensitiveString => "SensitiveString".into(),
        FieldType::DateTime => "DateTime".into(),
        FieldType::Bool => "bool".into(),
        FieldType::Int32 => "i32".into(),
        FieldType::Int64 => "i64".into(),
        FieldType::Json => "serde_json::Value".into(),
        FieldType::Named(name) if recursive => format!("::std::boxed::Box<{name}>"),
        FieldType::Named(name) | FieldType::Enum(name) => name.clone(),
        FieldType::List(inner) => format!("Vec<{}>", rust_type(inner, false)),
        FieldType::Map(inner) => format!("BTreeMap<String, {}>", rust_type(inner, false)),
    }
}

/// An open enum: a variant per declared value and `Unknown(String)` for any other, which
/// keeps the string as sent so a read-modify-write sends it back unchanged.
fn render_enum(out: &mut String, schema: &Schema, values: &[String]) {
    let name = &schema.name;
    out.push_str(&doc_comment(
        &format!(
            "`{name}`: the values Fizzy declares, and `Unknown` for one it adds later. Open, so a\nnew value decodes rather than failing the response, keeps its exact string, and is sent\nback unchanged."
        ),
        "",
    ));
    out.push_str("#[derive(Debug, Clone, PartialEq, Eq, Hash)]\n#[non_exhaustive]\n");
    let _ = writeln!(out, "pub enum {name} {{");
    for value in values {
        let _ = writeln!(out, "    /// `{value}`.\n    {},", variant_name(value));
    }
    out.push_str("    /// A value this SDK does not list, kept as Fizzy sent it.\n    Unknown(String),\n}\n\n");

    let _ = writeln!(out, "impl {name} {{");
    out.push_str("    /// The value as Fizzy spells it.\n    pub fn as_str(&self) -> &str {\n        match self {\n");
    for value in values {
        let _ = writeln!(
            out,
            "            {name}::{} => {value:?},",
            variant_name(value)
        );
    }
    let _ = writeln!(out, "            {name}::Unknown(value) => value,");
    out.push_str("        }\n    }\n\n");
    out.push_str("    /// Whether this is a value the SDK lists: false only for `Unknown`. Every declared\n    /// value decodes, and converts, to its own variant, so an `Unknown` holding a declared\n    /// spelling arises only by building one by hand.\n");
    let _ = writeln!(
        out,
        "    pub fn is_known(&self) -> bool {{\n        !matches!(self, {name}::Unknown(_))\n    }}\n}}\n"
    );

    let _ = writeln!(out, "impl From<&str> for {name} {{");
    out.push_str("    fn from(value: &str) -> Self {\n        match value {\n");
    for value in values {
        let _ = writeln!(
            out,
            "            {value:?} => {name}::{},",
            variant_name(value)
        );
    }
    let _ = writeln!(
        out,
        "            other => {name}::Unknown(other.to_string()),"
    );
    out.push_str("        }\n    }\n}\n\n");

    // An owned string becomes an unknown value without a second allocation.
    let _ = writeln!(out, "impl From<String> for {name} {{");
    out.push_str("    fn from(value: String) -> Self {\n        match value.as_str() {\n");
    for value in values {
        let _ = writeln!(
            out,
            "            {value:?} => {name}::{},",
            variant_name(value)
        );
    }
    let _ = writeln!(out, "            _ => {name}::Unknown(value),");
    out.push_str("        }\n    }\n}\n\n");

    // No declared value is a better default than another, and the first would be sent as if
    // the caller had chosen it: the default is the empty unknown value, the `\"\"` a required
    // string field defaulted to before it was an enum.
    let _ = writeln!(
        out,
        "impl Default for {name} {{\n    /// The empty, unknown value (`\"\"`), not any value Fizzy declares.\n    fn default() -> Self {{\n        Self::Unknown(String::new())\n    }}\n}}\n"
    );
    let _ = writeln!(
        out,
        "impl std::fmt::Display for {name} {{\n    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {{\n        f.write_str(self.as_str())\n    }}\n}}\n"
    );
    let _ = writeln!(
        out,
        "impl Serialize for {name} {{\n    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {{\n        serializer.serialize_str(self.as_str())\n    }}\n}}\n"
    );
    let _ = writeln!(
        out,
        "impl<'de> Deserialize<'de> for {name} {{\n    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {{\n        Ok(Self::from(String::deserialize(deserializer)?))\n    }}\n}}\n"
    );
}
