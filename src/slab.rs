//! Storage grown in fixed chunks, addressed by u32 id. Unlike `Vec`, it
//! never reallocates or doubles: the most it holds unused is one chunk,
//! which matters when the same structures hold millions of orders.

const SHIFT: u32 = 8;
pub const CHUNK: usize = 1 << SHIFT;
const MASK: u32 = (CHUNK - 1) as u32;

pub struct Chunked<T> {
    chunks: Vec<Vec<T>>, // every chunk but the last is full
    len: usize,
}

impl<T> Default for Chunked<T> {
    fn default() -> Self {
        Chunked { chunks: Vec::new(), len: 0 }
    }
}

impl<T> Chunked<T> {
    #[inline]
    pub fn len(&self) -> usize {
        self.len
    }
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }
    #[inline]
    pub fn get(&self, i: u32) -> &T {
        &self.chunks[(i >> SHIFT) as usize][(i & MASK) as usize]
    }
    #[inline]
    pub fn get_mut(&mut self, i: u32) -> &mut T {
        &mut self.chunks[(i >> SHIFT) as usize][(i & MASK) as usize]
    }
    pub fn push(&mut self, v: T) -> u32 {
        if self.len == self.chunks.len() * CHUNK {
            self.chunks.push(Vec::with_capacity(CHUNK));
        }
        self.chunks.last_mut().unwrap().push(v);
        self.len += 1;
        (self.len - 1) as u32
    }
    pub fn pop(&mut self) -> Option<T> {
        let last = self.chunks.last_mut()?;
        let v = last.pop()?;
        if last.is_empty() {
            self.chunks.pop();
        }
        self.len -= 1;
        Some(v)
    }
    /// Removes item `i`, moving the last item into its place.
    pub fn swap_remove(&mut self, i: u32) -> T {
        let last = self.pop().expect("swap_remove on empty");
        if i as usize == self.len {
            last
        } else {
            std::mem::replace(self.get_mut(i), last)
        }
    }
    pub fn clear(&mut self) {
        self.chunks = Vec::new();
        self.len = 0;
    }
    pub fn iter(&self) -> impl Iterator<Item = &T> {
        self.chunks.iter().flatten()
    }
}
