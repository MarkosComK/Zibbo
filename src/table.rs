//! Open-addressing table of u32 ids, keyed by an i64 that the caller looks
//! up from the id (the order index stored in a node or record). Storing only
//! the 4-byte id, not the key, keeps it about 5 bytes per entry, against
//! 16+ for a `HashMap<i64, u32>`. Linear probing, backward-shift deletion
//! (no tombstones), Fibonacci hashing.

const EMPTY: u32 = u32::MAX;

#[derive(Default)]
pub struct IdTable {
    slots: Vec<u32>,
    len: usize,
    shift: u32,
}

impl IdTable {
    pub fn len(&self) -> usize {
        self.len
    }
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    #[inline]
    fn home(&self, key: i64) -> usize {
        ((key as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15) >> self.shift) as usize
    }
    #[inline]
    fn mask(&self) -> usize {
        self.slots.len() - 1
    }

    #[inline]
    fn find(&self, key: i64, key_of: impl Fn(u32) -> i64) -> Option<usize> {
        if self.len == 0 {
            return None;
        }
        let mask = self.mask();
        let mut i = self.home(key);
        loop {
            let s = self.slots[i];
            if s == EMPTY {
                return None;
            }
            if key_of(s) == key {
                return Some(i);
            }
            i = (i + 1) & mask;
        }
    }

    #[inline]
    pub fn get(&self, key: i64, key_of: impl Fn(u32) -> i64) -> Option<u32> {
        self.find(key, key_of).map(|i| self.slots[i])
    }

    /// Inserts `id` for `key`, which must not be present.
    pub fn insert(&mut self, key: i64, id: u32, key_of: impl Fn(u32) -> i64) {
        if (self.len + 1) * 5 > self.slots.len() * 4 {
            self.grow(&key_of);
        }
        let mask = self.mask();
        let mut i = self.home(key);
        while self.slots[i] != EMPTY {
            i = (i + 1) & mask;
        }
        self.slots[i] = id;
        self.len += 1;
    }

    /// Points `key` at a different id (call while `key_of(old id)` still
    /// returns `key`).
    pub fn repoint(&mut self, key: i64, new_id: u32, key_of: impl Fn(u32) -> i64) {
        if let Some(i) = self.find(key, key_of) {
            self.slots[i] = new_id;
        }
    }

    pub fn remove(&mut self, key: i64, key_of: impl Fn(u32) -> i64) -> Option<u32> {
        let mut i = self.find(key, &key_of)?;
        let id = self.slots[i];
        let mask = self.mask();
        let mut j = i;
        loop {
            j = (j + 1) & mask;
            let s = self.slots[j];
            if s == EMPTY {
                break;
            }
            let h = self.home(key_of(s));
            // move s back into the hole unless its home lies cyclically in (i, j]
            let stays = if i <= j { i < h && h <= j } else { i < h || h <= j };
            if !stays {
                self.slots[i] = s;
                i = j;
            }
        }
        self.slots[i] = EMPTY;
        self.len -= 1;
        if self.len == 0 {
            *self = IdTable::default();
        }
        Some(id)
    }

    fn grow(&mut self, key_of: &impl Fn(u32) -> i64) {
        let cap = (self.slots.len() * 2).max(16);
        let old = std::mem::replace(&mut self.slots, vec![EMPTY; cap]);
        self.shift = 64 - cap.trailing_zeros();
        let mask = cap - 1;
        for id in old.into_iter().filter(|&s| s != EMPTY) {
            let mut i = self.home(key_of(id));
            while self.slots[i] != EMPTY {
                i = (i + 1) & mask;
            }
            self.slots[i] = id;
        }
    }

    pub fn ids(&self) -> impl Iterator<Item = u32> + '_ {
        self.slots.iter().copied().filter(|&s| s != EMPTY)
    }

    pub fn clear(&mut self) {
        *self = IdTable::default();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn matches_a_hashmap_under_random_churn() {
        let mut keys: Vec<i64> = Vec::new(); // id -> key
        let mut t = IdTable::default();
        let mut reference: HashMap<i64, u32> = HashMap::new();
        let mut rng = crate::feed::Rng::new(9);
        for _ in 0..200_000 {
            if reference.is_empty() || rng.below(100) < 55 {
                let key = (rng.below(1 << 20) as i64) << (rng.below(3) * 7);
                if reference.contains_key(&key) {
                    continue;
                }
                keys.push(key);
                let id = (keys.len() - 1) as u32;
                t.insert(key, id, |i| keys[i as usize]);
                reference.insert(key, id);
            } else {
                let &key = reference.keys().nth(rng.below(reference.len() as u64) as usize).unwrap();
                assert_eq!(t.remove(key, |i| keys[i as usize]), reference.remove(&key));
            }
        }
        assert_eq!(t.len(), reference.len());
        for (&k, &v) in &reference {
            assert_eq!(t.get(k, |i| keys[i as usize]), Some(v));
        }
        assert_eq!(t.get(-5, |i| keys[i as usize]), None);
    }
}
