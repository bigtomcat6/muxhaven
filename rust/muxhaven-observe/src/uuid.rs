use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// Canonical UUID value. Foundation renders UUIDs as lowercase hyphenated text.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct Uuid([u8; 16]);

impl Uuid {
    pub fn parse(value: &str) -> Option<Self> {
        let bytes = value.as_bytes();
        if bytes.len() != 36
            || bytes[8] != b'-'
            || bytes[13] != b'-'
            || bytes[18] != b'-'
            || bytes[23] != b'-'
        {
            return None;
        }
        let mut raw = [0u8; 16];
        let mut out = 0;
        let mut high = None;
        for (index, byte) in bytes.iter().copied().enumerate() {
            if matches!(index, 8 | 13 | 18 | 23) {
                continue;
            }
            let nibble = match byte {
                b'0'..=b'9' => byte - b'0',
                b'a'..=b'f' => byte - b'a' + 10,
                b'A'..=b'F' => byte - b'A' + 10,
                _ => return None,
            };
            match high.take() {
                Some(upper) => {
                    raw[out] = (upper << 4) | nibble;
                    out += 1;
                }
                None => high = Some(nibble),
            }
        }
        Some(Self(raw))
    }

    /// A fresh random UUID; entropy failure is a startup/request-building error.
    pub fn random() -> Result<Self, ()> {
        let mut raw = [0u8; 16];
        for _ in 0..8 {
            let result = unsafe { libc::getentropy(raw.as_mut_ptr().cast(), raw.len()) };
            if result == 0 {
                raw[6] = (raw[6] & 0x0f) | 0x40;
                raw[8] = (raw[8] & 0x3f) | 0x80;
                return Ok(Self(raw));
            }
            if std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
                return Err(());
            }
        }
        Err(())
    }

    pub fn to_text(self) -> String {
        let mut out = String::with_capacity(36);
        for (index, byte) in self.0.iter().copied().enumerate() {
            if matches!(index, 4 | 6 | 8 | 10) {
                out.push('-');
            }
            out.push(char::from_digit((byte >> 4) as u32, 16).expect("nibble"));
            out.push(char::from_digit((byte & 0x0f) as u32, 16).expect("nibble"));
        }
        out
    }
}

impl Serialize for Uuid {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.to_text())
    }
}

impl<'de> Deserialize<'de> for Uuid {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let text = String::deserialize(deserializer)?;
        Self::parse(&text).ok_or_else(|| serde::de::Error::custom("invalid UUID"))
    }
}

/// `TerminalSessionID` and other Host identities use a `rawValue` envelope.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct WrappedUuid(pub Uuid);

impl Serialize for WrappedUuid {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeStruct;
        let mut state = serializer.serialize_struct("WrappedUuid", 1)?;
        state.serialize_field("rawValue", &self.0)?;
        state.end()
    }
}

impl<'de> Deserialize<'de> for WrappedUuid {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Envelope {
            raw_value: Uuid,
        }
        let envelope = Envelope::deserialize(deserializer)?;
        Ok(Self(envelope.raw_value))
    }
}

/// `HarnessSessionID` uses the same `rawValue` envelope with a free-form string.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WrappedString {
    pub raw_value: String,
}
