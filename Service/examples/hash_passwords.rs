use std::io::{self, Read};

use password_auth::generate_hash;
use serde::{Deserialize, Serialize};

#[derive(Deserialize)]
struct UserInput {
    username: String,
    password: String,
}

#[derive(Serialize)]
struct UserHash {
    username: String,
    password_hash: String,
}

fn main() -> anyhow::Result<()> {
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let users: Vec<UserInput> = serde_json::from_str(&input)?;
    let hashes = users
        .into_iter()
        .map(|user| {
            anyhow::ensure!(!user.username.trim().is_empty(), "用户名不能为空");
            anyhow::ensure!(!user.password.is_empty(), "密码不能为空");
            Ok(UserHash {
                username: user.username.trim().to_owned(),
                password_hash: generate_hash(user.password),
            })
        })
        .collect::<anyhow::Result<Vec<_>>>()?;
    serde_json::to_writer(io::stdout(), &hashes)?;
    Ok(())
}
