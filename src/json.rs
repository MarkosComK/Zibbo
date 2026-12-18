//! Minimal JSON writer (no dependencies), same shape as the Java harness'.

pub struct Json {
    out: String,
    first: Vec<bool>,
}

impl Default for Json {
    fn default() -> Self {
        Self::new()
    }
}

impl Json {
    pub fn new() -> Json {
        Json { out: String::new(), first: Vec::new() }
    }
    fn sep(&mut self) {
        if let Some(f) = self.first.last_mut() {
            if !*f {
                self.out.push(',');
            }
            *f = false;
            self.out.push('\n');
            self.out.push_str(&"  ".repeat(self.first.len()));
        }
    }
    pub fn open(&mut self) -> &mut Self {
        self.out.push('{');
        self.first.push(true);
        self
    }
    pub fn open_array(&mut self) -> &mut Self {
        self.out.push('[');
        self.first.push(true);
        self
    }
    pub fn open_item(&mut self) -> &mut Self {
        self.sep();
        self.open()
    }
    pub fn close(&mut self) -> &mut Self {
        self.first.pop();
        self.out.push('\n');
        self.out.push_str(&"  ".repeat(self.first.len()));
        self.out.push('}');
        self
    }
    pub fn close_array(&mut self) -> &mut Self {
        self.first.pop();
        self.out.push('\n');
        self.out.push_str(&"  ".repeat(self.first.len()));
        self.out.push(']');
        self
    }
    pub fn key(&mut self, k: &str) -> &mut Self {
        self.sep();
        self.out.push('"');
        self.out.push_str(k);
        self.out.push_str("\": ");
        self
    }
    pub fn str(&mut self, k: &str, v: &str) -> &mut Self {
        self.key(k);
        self.out.push('"');
        self.out.push_str(&v.replace('\\', "\\\\").replace('"', "\\\""));
        self.out.push('"');
        self
    }
    pub fn int(&mut self, k: &str, v: i64) -> &mut Self {
        self.key(k);
        self.out.push_str(&v.to_string());
        self
    }
    pub fn num(&mut self, k: &str, v: f64) -> &mut Self {
        self.key(k);
        self.out.push_str(&format!("{:.4}", if v.is_finite() { v } else { 0.0 }));
        self
    }
    pub fn finish(&self) -> String {
        format!("{}\n", self.out)
    }
}
