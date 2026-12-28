/// Positional arguments and options, checked against what a command accepts.
pub struct Args {
    positional: Vec<String>,
    values: Vec<(String, String)>,
    switches: Vec<String>,
}

impl Args {
    pub fn parse(args: &[String], values: &[&str], switches: &[&str]) -> Result<Args, String> {
        let mut out = Args {
            positional: Vec::new(),
            values: Vec::new(),
            switches: Vec::new(),
        };
        let mut rest = args.iter();
        while let Some(arg) = rest.next() {
            if values.contains(&arg.as_str()) {
                let value = rest.next().ok_or_else(|| format!("{arg} needs a value"))?;
                if out.get(arg).is_some() {
                    return Err(format!("{arg} was given twice"));
                }
                out.values.push((arg.clone(), value.clone()));
            } else if switches.contains(&arg.as_str()) {
                out.switches.push(arg.clone());
            } else if arg == "--" {
                // What follows is a name, even if it starts with a dash.
                out.positional.extend(rest.by_ref().cloned());
            } else if arg.starts_with("--") {
                return Err(format!("unknown option {arg}"));
            } else {
                out.positional.push(arg.clone());
            }
        }
        Ok(out)
    }

    pub fn one(&self, what: &str) -> Result<&str, String> {
        match &self.positional[..] {
            [only] => Ok(only),
            [] => Err(format!("expected {what}")),
            [_, extra, ..] => Err(format!(
                "unexpected {extra}; put names with spaces in quotes"
            )),
        }
    }

    pub fn all(&self) -> &[String] {
        &self.positional
    }

    pub fn optional(&self) -> Result<Option<&str>, String> {
        match self.positional.is_empty() {
            true => Ok(None),
            false => self.one("").map(Some),
        }
    }

    pub fn none(&self) -> Result<(), String> {
        match self.positional.first() {
            None => Ok(()),
            Some(extra) => Err(format!("unexpected {extra}")),
        }
    }

    pub fn get(&self, name: &str) -> Option<&str> {
        let found = self.values.iter().find(|(n, _)| n == name);
        found.map(|(_, v)| v.as_str())
    }

    pub fn has(&self, name: &str) -> bool {
        self.switches.iter().any(|s| s == name)
    }

    pub fn number(&self, name: &str) -> Result<Option<f64>, String> {
        let Some(text) = self.get(name) else {
            return Ok(None);
        };
        match text.parse::<f64>() {
            Ok(v) if v.is_finite() => Ok(Some(v)),
            _ => Err(format!("{name}: not a number: {text}")),
        }
    }

    /// Result numbers such as `1,3`.
    pub fn ranks(&self, name: &str) -> Result<Vec<usize>, String> {
        let Some(text) = self.get(name) else {
            return Ok(Vec::new());
        };
        text.split(',')
            .map(|n| match n.trim().parse::<usize>() {
                Ok(n) if n > 0 => Ok(n),
                _ => Err(format!(
                    "{name}: expected result numbers like 1,3, got {text}"
                )),
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(args: &[&str]) -> Result<Args, String> {
        let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
        Args::parse(&args, &["--good", "--limit"], &["--json"])
    }

    #[test]
    fn mixes_names_options_and_switches() {
        let a = parse(&["--json", "a kick.wav", "--good", "1, 3", "--limit", "5"]).unwrap();
        assert_eq!(a.one("x"), Ok("a kick.wav"));
        assert_eq!(a.ranks("--good"), Ok(vec![1, 3]));
        assert_eq!(a.number("--limit"), Ok(Some(5.0)));
        assert!(a.has("--json"));
        assert_eq!(
            parse(&["--", "--odd.wav"]).unwrap().one("x"),
            Ok("--odd.wav")
        );
    }

    #[test]
    fn refuses_what_it_does_not_understand() {
        assert!(parse(&["--nope"]).is_err());
        assert!(parse(&["--limit"]).is_err());
        assert!(parse(&["--limit", "1", "--limit", "2"]).is_err());
        assert!(parse(&["--limit", "nan"])
            .unwrap()
            .number("--limit")
            .is_err());
        for bad in ["0", "a", "1,,2", ""] {
            assert!(parse(&["--good", bad]).unwrap().ranks("--good").is_err());
        }
        assert!(parse(&["a", "b"]).unwrap().one("x").is_err());
    }
}
