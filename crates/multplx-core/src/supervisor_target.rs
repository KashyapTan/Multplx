//! Supervisor endpoint discovery from `bin/mx-supervisor-target-lib.sh`.

/// Default target outside a detected backend.
pub const DEFAULT_TARGET: &str = "broker:0";
/// Default backend outside a detected backend.
pub const DEFAULT_BACKEND: &str = "tmux";

/// Environment inputs to deterministic supervisor discovery.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct SupervisorEnvironment {
    /// Explicit target override.
    pub target: Option<String>,
    /// Explicit backend override.
    pub backend: Option<String>,
    /// Current tmux pane marker.
    pub tmux_pane: Option<String>,
}

/// One discovered value plus whether it came from positive evidence.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Discovery {
    /// Target or backend text.
    pub value: String,
    /// False only for the legacy fallback.
    pub detected: bool,
}

/// Resolve target with explicit, tmux, fallback precedence.
#[must_use]
pub fn target(environment: &SupervisorEnvironment) -> Discovery {
    if let Some(value) = environment
        .target
        .as_ref()
        .filter(|value| !value.is_empty())
    {
        return Discovery {
            value: value.clone(),
            detected: true,
        };
    }
    if let Some(value) = environment
        .tmux_pane
        .as_ref()
        .filter(|value| !value.is_empty())
    {
        return Discovery {
            value: value.clone(),
            detected: true,
        };
    }
    Discovery {
        value: DEFAULT_TARGET.to_owned(),
        detected: false,
    }
}

/// Resolve backend independently with the same precedence.
#[must_use]
pub fn backend(environment: &SupervisorEnvironment) -> Discovery {
    if let Some(value) = environment
        .backend
        .as_ref()
        .filter(|value| !value.is_empty())
    {
        return Discovery {
            value: value.clone(),
            detected: true,
        };
    }
    if environment
        .tmux_pane
        .as_ref()
        .is_some_and(|value| !value.is_empty())
    {
        return Discovery {
            value: "tmux".to_owned(),
            detected: true,
        };
    }
    Discovery {
        value: DEFAULT_BACKEND.to_owned(),
        detected: false,
    }
}

#[cfg(test)]
mod tests {
    use super::{SupervisorEnvironment, backend, target};

    #[test]
    fn tmux_pane_identifies_target() {
        let environment = SupervisorEnvironment {
            tmux_pane: Some("%7".to_owned()),
            ..SupervisorEnvironment::default()
        };
        assert_eq!(target(&environment).value, "%7");
        assert_eq!(backend(&environment).value, "tmux");
    }
}
