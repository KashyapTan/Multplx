//! Providers receive only handles scoped to this authenticated execution.
//! A handle is never sufficient to authorize reading the backing object.
use crate::protocol::{ChatImage, Target};
use serde_json::Value;
use std::path::{Component, Path};

pub(crate) fn image_handle(actor: &Target, image: &ChatImage) -> String {
    super::digest(&("mx-image/v1", actor, &image.sha256))
}

#[derive(Debug, PartialEq)]
pub enum ImageRequest {
    List { offset: usize },
    Show(Vec<ImageInput>),
}

#[derive(Debug, Eq, PartialEq, Ord, PartialOrd)]
pub enum ImageInput {
    Id(String),
    Path(String),
}

impl ImageRequest {
    /// The closed schema has checked the field names, lengths and types.
    /// Keep the mutually exclusive alternatives identical across adapters.
    pub(super) fn parse(args: &Value) -> Result<Self, String> {
        match args["action"].as_str() {
            Some("list") if args.get("images").is_none() => Ok(Self::List {
                offset: args["offset"].as_u64().unwrap_or_default() as usize,
            }),
            Some("show") if args.get("offset").is_none() => {
                let entries = args["images"].as_array().ok_or("Select images to show.")?;
                let selections = entries
                    .iter()
                    .map(|item| match (item["id"].as_str(), item["path"].as_str()) {
                        (Some(id), None)
                            if id
                                .bytes()
                                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()) =>
                        {
                            Ok(ImageInput::Id(id.into()))
                        }
                        (None, Some(path))
                            if !path.contains(char::is_control)
                                && Path::new(path).components().all(|part| {
                                    matches!(part, Component::CurDir | Component::Normal(_))
                                }) =>
                        {
                            Ok(ImageInput::Path(path.into()))
                        }
                        _ => Err("Choose one listed id or one relative output path per image."),
                    })
                    .collect::<Result<_, _>>()?;
                Ok(Self::Show(selections))
            }
            _ => Err("Use list to find images, then show with your selection.".into()),
        }
    }
}
