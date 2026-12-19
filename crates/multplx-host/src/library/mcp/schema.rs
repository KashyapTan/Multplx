//! A small, bounded input-schema subset. Unknown validation keywords and
//! references make a tool unavailable. Do not fetch schemas or compile
//! server-supplied regexes. Limit work even for nested alternatives.
use serde_json::Value;
use std::cmp::Ordering;

const TYPES: &[&str] = &[
    "number", "integer", "object", "string", "array", "boolean", "null",
];

pub(super) fn supported(schema: &Value) -> bool {
    schema["type"] == "object" && valid(schema, schema, 0, &mut 512)
}

// Only resolve direct, local definitions. The traversal budget rejects
// cycles and exponential expansion without flattening or cloning the graph.
fn definition<'a>(root: &'a Value, reference: &Value) -> Option<&'a Value> {
    let path = reference.as_str()?.strip_prefix("#/")?;
    let (defs, name) = path.split_once('/')?;
    if !matches!(defs, "$defs" | "definitions") || name.is_empty() || name.contains(['/', '~', '%'])
    {
        return None;
    }
    root[defs].get(name)
}

fn valid(root: &Value, schema: &Value, depth: usize, left: &mut usize) -> bool {
    if depth > 12 || *left == 0 {
        return false;
    }
    *left -= 1;
    let Some(fields) = schema.as_object() else {
        return false;
    };
    fields.iter().all(|(key, v)| match key.as_str() {
        "title" | "description" | "default" | "examples" | "deprecated" | "$comment"
        | "readOnly" | "writeOnly" => true,
        "$defs" | "definitions" => depth == 0 && v.is_object(),
        "$ref" => definition(root, v).is_some_and(|child| valid(root, child, depth + 1, left)),
        "$schema" => v == "https://json-schema.org/draft/2020-12/schema",
        "type" => {
            v.as_str().is_some_and(|s| TYPES.contains(&s))
                || v.as_array().is_some_and(|a| {
                    !a.is_empty()
                        && a.len() <= TYPES.len()
                        && a.iter()
                            .all(|t| t.as_str().is_some_and(|s| TYPES.contains(&s)))
                })
        }
        "properties" => v.as_object().is_some_and(|props| {
            props
                .values()
                .all(|child| valid(root, child, depth + 1, left))
        }),
        "required" => v
            .as_array()
            .is_some_and(|a| a.len() <= 256 && a.iter().all(Value::is_string)),
        "additionalProperties" | "items" => v.is_boolean() || valid(root, v, depth + 1, left),
        "enum" => v.as_array().is_some_and(|a| {
            !a.is_empty() && a.len() <= 256 && a.iter().all(|i| !i.is_object() && !i.is_array())
        }),
        "const" => !v.is_object() && !v.is_array(),
        "minLength" | "maxLength" | "minItems" | "maxItems" | "minProperties" | "maxProperties" => {
            v.is_u64()
        }
        "minimum" | "maximum" | "exclusiveMinimum" | "exclusiveMaximum" => v.is_number(),
        "anyOf" | "oneOf" | "allOf" => v.as_array().is_some_and(|a| {
            !a.is_empty() && a.iter().all(|child| valid(root, child, depth + 1, left))
        }),
        _ => false,
    })
}

// JSON Schema treats 1 and 1.0 alike. Keep integer tokens exact across
// the full i64/u64 range, including bounds above the f64 precision limit.
fn integer(v: &Value) -> Option<i128> {
    if let Some(i) = v.as_i64() {
        return Some(i.into());
    }
    if let Some(i) = v.as_u64() {
        return Some(i.into());
    }
    let n = v.as_f64()?;
    (n.fract() == 0.0 && n.abs() <= u64::MAX as f64).then_some(n as i128)
}

fn compare(a: &Value, b: &Value) -> Option<Ordering> {
    if let (Some(a), Some(b)) = (integer(a), integer(b)) {
        return Some(a.cmp(&b));
    }
    // Any remaining fractional f64 is smaller than 2^53. Floats beyond
    // the entire integer token range are strictly outside it.
    a.as_f64()?.partial_cmp(&b.as_f64()?)
}

fn equal(a: &Value, b: &Value) -> bool {
    a == b || compare(a, b) == Some(Ordering::Equal)
}

fn matches_type(t: &Value, x: &Value) -> bool {
    match t.as_str() {
        Some("object") => x.is_object(),
        Some("array") => x.is_array(),
        Some("integer") => x.as_f64().is_some_and(|n| n.fract() == 0.0),
        Some("number") => x.is_number(),
        Some("string") => x.is_string(),
        Some("boolean") => x.is_boolean(),
        Some("null") => x.is_null(),
        _ => t
            .as_array()
            .is_some_and(|a| a.iter().any(|t| matches_type(t, x))),
    }
}

pub(super) fn accepts(schema: &Value, x: &Value) -> bool {
    let mut left = 65536;
    matches_schema(schema, schema, x, &mut left) && left != 0
}

fn matches_schema(root: &Value, schema: &Value, x: &Value, left: &mut usize) -> bool {
    if *left == 0 {
        return false;
    }
    *left -= 1;
    if let Some(flag) = schema.as_bool() {
        return flag;
    }
    let Some(fields) = schema.as_object() else {
        return false;
    };
    fields.iter().all(|(key, v)| match key.as_str() {
        "$ref" => definition(root, v).is_some_and(|child| matches_schema(root, child, x, left)),
        "type" => matches_type(v, x),
        "enum" => v
            .as_array()
            .is_some_and(|a| a.iter().any(|item| equal(item, x))),
        "const" => equal(v, x),
        "anyOf" => v
            .as_array()
            .is_some_and(|a| a.iter().any(|c| matches_schema(root, c, x, left))),
        "oneOf" => v.as_array().is_some_and(|a| {
            a.iter()
                .filter(|c| matches_schema(root, c, x, left))
                .take(2)
                .count()
                == 1
        }),
        "allOf" => v
            .as_array()
            .is_some_and(|a| a.iter().all(|c| matches_schema(root, c, x, left))),
        "required" if x.is_object() => v.as_array().is_some_and(|a| {
            a.iter()
                .all(|k| k.as_str().is_some_and(|s| x.get(s).is_some()))
        }),
        "properties" if x.is_object() => v.as_object().is_some_and(|a| {
            a.iter().all(|(k, c)| {
                x.get(k)
                    .is_none_or(|item| matches_schema(root, c, item, left))
            })
        }),
        "additionalProperties" => x.as_object().is_none_or(|obj| {
            obj.iter().all(|(k, item)| {
                schema["properties"].get(k).is_some() || matches_schema(root, v, item, left)
            })
        }),
        "items" => x
            .as_array()
            .is_none_or(|a| a.iter().all(|item| matches_schema(root, v, item, left))),
        "minLength" => x
            .as_str()
            .is_none_or(|s| s.chars().count() as u64 >= v.as_u64().unwrap_or_default()),
        "maxLength" => x
            .as_str()
            .is_none_or(|s| s.chars().count() as u64 <= v.as_u64().unwrap_or_default()),
        "minItems" => x
            .as_array()
            .is_none_or(|a| a.len() as u64 >= v.as_u64().unwrap_or_default()),
        "maxItems" => x
            .as_array()
            .is_none_or(|a| a.len() as u64 <= v.as_u64().unwrap_or_default()),
        "minProperties" => x
            .as_object()
            .is_none_or(|a| a.len() as u64 >= v.as_u64().unwrap_or_default()),
        "maxProperties" => x
            .as_object()
            .is_none_or(|a| a.len() as u64 <= v.as_u64().unwrap_or_default()),
        "minimum" => compare(x, v) != Some(Ordering::Less),
        "maximum" => compare(x, v) != Some(Ordering::Greater),
        "exclusiveMinimum" => compare(x, v).is_none_or(|o| o == Ordering::Greater),
        "exclusiveMaximum" => compare(x, v).is_none_or(|o| o == Ordering::Less),
        _ => true, // Only called after valid() accepted every keyword.
    })
}
