//! Versioned UTF-8 transfer envelope. V1 fixes the KDF cost and sizes so a
//! file cannot request arbitrary work. Never send inputs or causes to the UI.
use anyhow::{Result, anyhow, ensure};
use aws_lc_rs::{
    aead::{AES_256_GCM, Aad, NONCE_LEN, Nonce, RandomizedNonceKey},
    pbkdf2, rand,
};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::Value;
use std::num::NonZeroU32;
use zeroize::Zeroizing;

// ASCII prefix followed by base64url(salt || nonce || ciphertext || tag).
const PREFIX: &str = "togata1.";
const SALT: usize = 16;
const HEADER: usize = SALT + NONCE_LEN;
const ROUNDS: NonZeroU32 = NonZeroU32::new(600_000).unwrap();
const LIMIT: usize = 16 * 1024 * 1024;
const ERROR: &str = "迁移数据无效或口令不正确。";

fn key(password: &str, salt: &[u8]) -> Result<RandomizedNonceKey> {
    let mut bytes = Zeroizing::new([0_u8; 32]);
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        ROUNDS,
        salt,
        password.as_bytes(),
        &mut *bytes,
    );
    RandomizedNonceKey::new(&AES_256_GCM, &*bytes).map_err(|_| anyhow!(ERROR))
}

fn seal(data: &str, password: &str) -> Result<String> {
    ensure!((1..=LIMIT).contains(&data.len()), ERROR);
    let mut packet = Zeroizing::new(Vec::with_capacity(HEADER + data.len() + AES_256_GCM.tag_len()));
    packet.resize(HEADER, 0);
    rand::fill(&mut packet[..SALT]).map_err(|_| anyhow!(ERROR))?;
    let cipher = key(password, &packet[..SALT])?;
    packet.extend_from_slice(data.as_bytes());
    let (nonce, tag) = cipher
        .seal_in_place_separate_tag(Aad::from(PREFIX), &mut packet[HEADER..])
        .map_err(|_| anyhow!(ERROR))?;
    packet[SALT..HEADER].copy_from_slice(nonce.as_ref());
    packet.extend_from_slice(tag.as_ref());
    let mut envelope = PREFIX.to_owned();
    URL_SAFE_NO_PAD.encode_string(&*packet, &mut envelope);
    Ok(envelope)
}

fn open(envelope: &str, password: &str) -> Result<String> {
    let encoded = envelope.strip_prefix(PREFIX).ok_or_else(|| anyhow!(ERROR))?;
    let overhead = HEADER + AES_256_GCM.tag_len();
    ensure!(
        encoded.len() <= base64::encoded_len(LIMIT + overhead, false).unwrap(),
        ERROR
    );
    let mut packet = Zeroizing::new(URL_SAFE_NO_PAD.decode(encoded).map_err(|_| anyhow!(ERROR))?);
    ensure!((overhead + 1..=overhead + LIMIT).contains(&packet.len()), ERROR);
    let (header, payload) = packet.split_at_mut(HEADER);
    let (salt, nonce) = header.split_at(SALT);
    let nonce = Nonce::try_assume_unique_for_key(nonce).map_err(|_| anyhow!(ERROR))?;
    let plain = key(password, salt)?
        .open_in_place(nonce, Aad::from(PREFIX), payload)
        .map_err(|_| anyhow!(ERROR))?;
    Ok(std::str::from_utf8(plain).map_err(|_| anyhow!(ERROR))?.to_owned())
}

pub(crate) fn command(data: &Value) -> Result<Value> {
    let arg = |name: &str| data[name].as_str().ok_or_else(|| anyhow!(ERROR));
    let password = arg("passphrase")?;
    ensure!(
        password.len() <= 1024
            && password.trim().chars().count() >= 8
            && !password.chars().any(char::is_control),
        ERROR
    );
    let result = match arg("op")? {
        "portableSeal" => seal(arg("data")?, password)?,
        "portableOpen" => open(arg("envelope")?, password)?,
        _ => return Err(anyhow!(ERROR)),
    };
    let mut reply = Value::Object(Default::default());
    reply["value"] = Value::String(result);
    Ok(reply)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const TEST_PASSWORD: &str = " 测试用的迁移口令🔑 ";
    const TEST_DATA: &str = r#"{"kind":"模拟配置","rows":[1,2,3]}"#;

    #[test]
    fn randomized_round_trip_preserves_exact_utf8() {
        let input = json!({"op":"portableSeal", "passphrase":TEST_PASSWORD, "data":TEST_DATA});
        let first = command(&input).unwrap();
        let second = command(&input).unwrap();
        assert!(first != second);
        let envelope = first["value"].as_str().unwrap();
        assert!(envelope.starts_with(PREFIX));
        assert!(!envelope.contains(TEST_PASSWORD) && !envelope.contains(TEST_DATA));
        let output = command(&json!({
            "op":"portableOpen", "passphrase":TEST_PASSWORD, "envelope":envelope
        }))
        .unwrap();
        assert!(output["value"] == TEST_DATA);
        assert!(open(envelope, TEST_PASSWORD.trim()).is_err());
    }

    #[test]
    fn rejects_modified_or_unprotected_input_without_echo() {
        let envelope = seal(TEST_DATA, TEST_PASSWORD).unwrap();
        let mut packet = URL_SAFE_NO_PAD.decode(&envelope[PREFIX.len()..]).unwrap();
        for offset in [0, SALT, HEADER, packet.len() - 1] {
            packet[offset] ^= 1;
            let modified = format!("{PREFIX}{}", URL_SAFE_NO_PAD.encode(&packet));
            assert_eq!(open(&modified, TEST_PASSWORD).unwrap_err().to_string(), ERROR);
            packet[offset] ^= 1;
        }
        for input in [TEST_DATA, "togata2.AAAA", "togata1.AAAA", "togata1.%%%"] {
            let result = command(&json!({
                "op":"portableOpen", "passphrase":TEST_PASSWORD, "envelope":input
            }));
            assert_eq!(result.unwrap_err().to_string(), ERROR);
        }
    }

    #[test]
    fn bounds_and_required_fields() {
        for passphrase in ["short", "        ", "pass\nphrase", &"x".repeat(1025)] {
            let result = command(&json!({
                "op":"portableSeal", "data":TEST_DATA, "passphrase":passphrase
            }));
            assert_eq!(result.unwrap_err().to_string(), ERROR);
        }
        assert!(command(&json!({"op":"portableSeal", "passphrase":TEST_PASSWORD})).is_err());
        assert!(command(&json!({"op":"other", "passphrase":TEST_PASSWORD})).is_err());
        assert!(seal("", TEST_PASSWORD).is_err());
        assert!(seal(&"x".repeat(LIMIT + 1), TEST_PASSWORD).is_err());
    }
}
