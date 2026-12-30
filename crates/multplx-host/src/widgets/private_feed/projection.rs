//! Stream through untrusted JSON. Only approved names, JS-safe integers and
//! booleans can enter the result. No response string or nested tree is kept.
use serde::de::{DeserializeSeed, Deserializer, Error, MapAccess, SeqAccess, Visitor};
use serde_json::{Map, Value};
use std::fmt;
use zeroize::Zeroizing;

const MAX_INTEGER: u64 = (1 << 53) - 1;
const INVALID: &str = "unsupported widget data";

pub(super) fn select(data: &[u8], fields: &[String], bearer: &str) -> Result<Value, ()> {
    let mut projection = Projection {
        fields,
        bearer,
        output: Map::new(),
        remaining: 8192,
    };
    let mut json = serde_json::Deserializer::from_slice(data);
    Node(&mut projection, 0)
        .deserialize(&mut json)
        .map_err(drop)?;
    json.end().map_err(drop)?;
    if projection.output.len() != fields.len() {
        return Err(());
    }
    Ok(Value::Object(projection.output))
}

struct Projection<'a> {
    fields: &'a [String],
    bearer: &'a str,
    output: Map<String, Value>,
    remaining: usize,
}

// A scalar may satisfy a selector only if it is an immediate child of the
// root object. Check decoded strings even inside discarded subtrees, since
// Unicode escapes can hide an echo from a byte-level check.
struct Node<'a, 'b>(&'a mut Projection<'b>, u8);

impl<'de> DeserializeSeed<'de> for Node<'_, '_> {
    type Value = Option<Value>;

    fn deserialize<D: Deserializer<'de>>(self, deserializer: D) -> Result<Self::Value, D::Error> {
        if self.1 > 16 || self.0.remaining == 0 {
            return Err(D::Error::custom(INVALID));
        }
        self.0.remaining -= 1;
        deserializer.deserialize_any(self)
    }
}

impl<'de> Visitor<'de> for Node<'_, '_> {
    type Value = Option<Value>;

    fn expecting(&self, formatter: &mut fmt::Formatter) -> fmt::Result {
        formatter.write_str("bounded widget data")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
        while let Some(key) = map.next_key::<String>()? {
            let key = Zeroizing::new(key);
            if key.contains(self.0.bearer) {
                return Err(A::Error::custom(INVALID));
            }
            let value = map.next_value_seed(Node(self.0, self.1 + 1))?;
            if self.1 == 0
                && let Some(name) = self.0.fields.iter().find(|name| **name == *key)
            {
                let value = value.ok_or_else(|| A::Error::custom(INVALID))?;
                if self.0.output.insert(name.clone(), value).is_some() {
                    return Err(A::Error::custom(INVALID));
                }
            }
        }
        Ok(None)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
        while seq.next_element_seed(Node(self.0, self.1 + 1))?.is_some() {}
        Ok(None)
    }

    fn visit_str<E: Error>(self, value: &str) -> Result<Self::Value, E> {
        if value.contains(self.0.bearer) {
            return Err(E::custom(INVALID));
        }
        Ok(None)
    }

    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(None)
    }

    fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
        Ok(None)
    }

    fn visit_i64<E>(self, n: i64) -> Result<Self::Value, E> {
        Ok((n.unsigned_abs() <= MAX_INTEGER).then(|| Value::from(n)))
    }

    fn visit_u64<E>(self, n: u64) -> Result<Self::Value, E> {
        Ok((n <= MAX_INTEGER).then(|| Value::from(n)))
    }

    fn visit_bool<E>(self, value: bool) -> Result<Self::Value, E> {
        Ok(Some(Value::Bool(value)))
    }
}
