//! Borrow bounded rows without deserializing provider assets or schemas.
use serde::{Deserialize, Deserializer};
use serde_json::value::RawValue;
pub(crate) fn small(v: Option<&RawValue>) -> Option<String> {
    let s = v?.get();
    (s.len() <= 1024)
        .then(|| serde_json::from_str(s).ok())
        .flatten()
}

pub(crate) struct Rows<'a, const MAX: usize>(pub(crate) Vec<&'a RawValue>);
impl<'de: 'a, 'a, const MAX: usize> Deserialize<'de> for Rows<'a, MAX> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct Bounded<const MAX: usize>;
        impl<'de, const MAX: usize> serde::de::Visitor<'de> for Bounded<MAX> {
            type Value = Rows<'de, MAX>;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("a bounded catalog")
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> std::result::Result<Self::Value, A::Error> {
                let mut rows = Vec::new();
                while let Some(item) = seq.next_element::<&RawValue>()? {
                    if rows.len() == MAX {
                        return Err(serde::de::Error::custom("catalog too large"));
                    }
                    rows.push(item)
                }
                Ok(Rows(rows))
            }
        }
        d.deserialize_seq(Bounded::<MAX>)
    }
}
