//! PAM runs in a process of its own, `deniald --pam`.
//!
//! Its modules start helpers and wait for them: pam_unix cannot read the
//! shadow file as the user and asks `unix_chkpwd`. The Dart VM in deniald
//! collects every child of the process while anything started from Dart is
//! still running, so a module could lose its helper and refuse the right
//! password. Its own process has no such neighbour.
//!
//! The process asks with a tag, a number and a text: a [`PromptStyle`] and the
//! length of the message, or [`RESULT`] and the PAM code. The answer is a
//! length and the bytes; closed input means there will be none.

use std::error::Error;
use std::ffi::{CStr, CString, OsStr, OsString, c_int};
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::AsFd;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};

use tracing::warn;

use super::{
    MAX_PAYLOAD_BYTES, PamApi, PamConversationContext, PamSteps, PromptStyle, SecureString,
    erase_bytes,
};

const RESULT: u8 = 0;
const CREDENTIALS: &str = "credentials";
const ACCOUNT_POLICY: &str = "account-policy";

/// Runs `steps` of the PAM `service` for the user. None where PAM could not.
pub(super) fn ask(
    service: &CStr,
    username: &CStr,
    steps: PamSteps,
    context: &mut PamConversationContext<'_>,
) -> Option<c_int> {
    // The running program, also after an update has replaced its file.
    let mut command = Command::new("/proc/self/exe");
    command
        .arg0("deniald")
        .arg("--pam")
        .args([service, username].map(|text| OsStr::from_bytes(text.to_bytes())));
    if steps.credentials {
        command.arg(CREDENTIALS);
    }
    if steps.account_policy {
        command.arg(ACCOUNT_POLICY);
    }
    converse(command, context)
        .inspect_err(|error| warn!(%error, "the PAM process gave no result"))
        .ok()
}

fn converse(mut command: Command, context: &mut PamConversationContext<'_>) -> io::Result<c_int> {
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut answers = child.stdin.take();
    let mut questions = child.stdout.take().expect("stdout is piped");
    let result = loop {
        let (tag, number) = match read_header(&mut questions) {
            Ok(header) => header,
            Err(error) => break Err(error),
        };
        let style = match tag {
            RESULT => break Ok(number as c_int),
            1 => PromptStyle::EchoOff,
            2 => PromptStyle::EchoOn,
            3 => PromptStyle::Info,
            _ => PromptStyle::Error,
        };
        let mut text = vec![0; number as usize];
        if let Err(error) = questions.read_exact(&mut text) {
            break Err(error);
        }
        let answer = if (context.cancelled)() {
            None
        } else {
            (context.conversation)(style, &String::from_utf8_lossy(&text))
        };
        let sent = answer.zip(answers.as_mut()).map(|(answer, answers)| {
            answers.write_all(&(answer.as_bytes().len() as u32).to_le_bytes())?;
            answers.write_all(answer.as_bytes())
        });
        if !matches!(sent, Some(Ok(()))) {
            answers = None;
        }
    };
    drop(answers);
    // Dart may have collected this child too: the result has come by the pipe.
    let _ = child.wait();
    result
}

/// `deniald --pam SERVICE USER [credentials] [account-policy]`.
pub fn run(arguments: impl Iterator<Item = OsString>) -> Result<(), Box<dyn Error>> {
    let mut arguments = arguments.map(|argument| CString::new(argument.into_vec()));
    let service = arguments.next().ok_or("no PAM service")??;
    let username = arguments.next().ok_or("no user")??;
    let steps = arguments.collect::<Result<Vec<_>, _>>()?;
    let asked = |step: &str| {
        steps
            .iter()
            .any(|asked| asked.to_bytes() == step.as_bytes())
    };

    // Unbuffered: no copy of the password stays in a buffer of the library.
    let mut input = File::from(io::stdin().as_fd().try_clone_to_owned()?);
    let output = File::from(io::stdout().as_fd().try_clone_to_owned()?);
    let mut conversation = |style: PromptStyle, text: &str| {
        write_message(&output, style as u8, text.len() as u32, text).ok()?;
        let mut length = [0; 4];
        input.read_exact(&mut length).ok()?;
        let length = u32::from_le_bytes(length) as usize;
        if length > MAX_PAYLOAD_BYTES {
            return None;
        }
        let mut bytes = vec![0; length];
        let answer = input.read_exact(&mut bytes).ok();
        let answer = answer.map(|()| SecureString::new(&bytes));
        erase_bytes(&mut bytes);
        answer
    };
    let mut context = PamConversationContext {
        conversation: &mut conversation,
        cancelled: &|| false,
    };
    let result = PamApi::load()?
        .run(
            &service,
            &username,
            PamSteps {
                credentials: asked(CREDENTIALS),
                account_policy: asked(ACCOUNT_POLICY),
            },
            &mut context,
        )
        .ok_or("PAM could not start")?;
    write_message(&output, RESULT, result as u32, "")?;
    Ok(())
}

fn read_header(input: &mut impl Read) -> io::Result<(u8, u32)> {
    let mut header = [0; 5];
    input.read_exact(&mut header)?;
    let [tag, number @ ..] = header;
    Ok((tag, u32::from_le_bytes(number)))
}

fn write_message(mut output: &File, tag: u8, number: u32, text: &str) -> io::Result<()> {
    let mut message = vec![tag];
    message.extend(number.to_le_bytes());
    message.extend(text.as_bytes());
    output.write_all(&message)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{PAM_AUTH_ERR, PAM_CONV_ERR, PAM_SUCCESS};

    /// What the PAM process does with pam_unix: asks for the password, reads
    /// the answer and sends PAM's code.
    const PAM_UNIX: &str = r#"
        printf '\001\012\000\000\000Password: '
        length=$(head -c 4 | od -An -tu4 | tr -d ' ')
        [ -n "$length" ] || { printf '\000\023\000\000\000'; exit; }
        if [ "$(head -c "$length")" = "right one" ]; then printf '\000\000\000\000\000'
        else printf '\000\007\000\000\000'; fi"#;

    fn unlock(script: &str, typed: Option<&str>) -> (Option<c_int>, Vec<String>) {
        let mut prompts = Vec::new();
        let mut conversation = |style: PromptStyle, text: &str| {
            prompts.push(format!("{style:?} {text}"));
            typed.map(|typed| SecureString::new(typed.as_bytes()))
        };
        let mut context = PamConversationContext {
            conversation: &mut conversation,
            cancelled: &|| false,
        };
        let mut command = Command::new("sh");
        command.args(["-c", script]);
        let result = converse(command, &mut context).ok();
        (result, prompts)
    }

    #[test]
    fn the_password_typed_on_the_lock_screen_reaches_pam_and_its_verdict_comes_back() {
        let prompt = vec!["EchoOff Password: ".to_owned()];
        assert_eq!(
            unlock(PAM_UNIX, Some("right one")),
            (Some(PAM_SUCCESS), prompt.clone())
        );
        assert_eq!(
            unlock(PAM_UNIX, Some("wrong")),
            (Some(PAM_AUTH_ERR), prompt.clone())
        );
        // The prompt was dismissed.
        assert_eq!(unlock(PAM_UNIX, None), (Some(PAM_CONV_ERR), prompt));
    }

    #[test]
    fn a_pam_process_that_died_never_unlocks() {
        assert_eq!(unlock("exit 0", Some("right one")), (None, vec![]));
    }
}
