//! Fixed Inkling Mini execution order. Weight IDs repeat; state offsets never do.
use crate::kv::{CacheError, Cursor, Slots};
use serde::Serialize;
use zun_model::InklingOrder;

const HISTORY: usize = 3 * (2 * 1024 + 2 * 2304);

#[derive(Debug, Serialize)]
pub struct Visit {
    pub index: usize,
    pub layer: usize,
    pub pass: Option<usize>,
    pub kv_start: usize,
    pub kv_capacity: usize,
    pub history_start: usize,
    pub starts_block: bool,
    pub uses_messages: bool,
}

#[derive(Serialize)]
pub struct Schedule {
    context: usize,
    kv_rows: usize,
    history_floats: usize,
    visits: Vec<Visit>,
}

impl Schedule {
    pub fn new(order: &InklingOrder, context: usize) -> Result<Self, CacheError> {
        if !(1..=4096).contains(&context) {
            return Err(CacheError::InvalidLayout);
        }
        let mut kv_rows = 0;
        let mut visits = Vec::with_capacity(48);
        for (index, &layer) in order.layers().iter().enumerate() {
            let pass = (6..42).contains(&index).then(|| (index - 6) / 12 + 1);
            let kv_capacity = if layer % 6 == 5 {
                context
            } else {
                context.min(1024)
            };
            visits.push(Visit {
                index,
                layer,
                pass,
                kv_start: kv_rows,
                kv_capacity,
                history_start: index * HISTORY,
                starts_block: layer.is_multiple_of(6),
                uses_messages: pass.is_some_and(|p| p > 1),
            });
            kv_rows += kv_capacity;
        }
        Ok(Self {
            context,
            kv_rows,
            history_floats: visits.len() * HISTORY,
            visits,
        })
    }

    /// One shared token position, independent ranges within each of the K and V arenas.
    pub fn slots(&self, index: usize, position: usize) -> Result<Slots, CacheError> {
        let v = self.visits.get(index).ok_or(CacheError::InvalidLayout)?;
        let local = Cursor::at(self.context, v.kv_capacity, position)?;
        Ok(Slots {
            written: v.kv_start + local.written,
            first: v.kv_start + local.first,
            ..local
        })
    }

    /// Evaluate the residual connections of a single token. The caller supplies
    /// attention and MLP bodies, including learned reads, gates and convolutions.
    /// Only the two intermediate loop blocks survive a restart, as messages.
    pub fn forward<B: Bodies>(&self, embedding: Row, bodies: &mut B) -> Result<Vec<Row>, B::Error> {
        self.run(&self.visits, embedding, bodies)
    }

    /// Stop before the first loop visit, retaining the embedding and prefix block.
    pub fn prefix<B: Bodies>(&self, embedding: Row, bodies: &mut B) -> Result<Vec<Row>, B::Error> {
        self.run(&self.visits[..6], embedding, bodies)
    }

    /// Stop at the end of a complete pass, before restarting or entering the tail.
    pub fn through_pass<B: Bodies>(
        &self,
        embedding: Row,
        bodies: &mut B,
        pass: LoopPass,
    ) -> Result<Vec<Row>, B::Error> {
        self.run(&self.visits[..6 + 12 * pass as usize], embedding, bodies)
    }

    fn run<B: Bodies>(&self, visits: &[Visit], embedding: Row, bodies: &mut B) -> Result<Vec<Row>, B::Error> {
        let mut active = Vec::with_capacity(5);
        active.push(embedding);
        let mut previous = Vec::with_capacity(2);
        for visit in visits {
            if visit.layer == 6 && visit.uses_messages {
                previous.clear();
                previous.extend(active.drain(2..));
            }
            let messages = if visit.uses_messages {
                previous.as_slice()
            } else {
                &[]
            };
            let update = bodies.attention(visit, &active, messages)?;
            if visit.starts_block {
                active.push(update);
            } else {
                add(&mut active, update);
            }
            let update = bodies.mlp(visit, &active, messages)?;
            add(&mut active, update);
        }
        Ok(active)
    }
}

pub type Row = [f32; 2304];

#[derive(Clone, Copy)]
pub enum LoopPass {
    First = 1,
    Second = 2,
    Third = 3,
}

fn add(active: &mut [Row], update: Row) {
    let running = active.last_mut().expect("embedding is always present");
    for (dst, x) in running.iter_mut().zip(update) {
        *dst += x;
    }
}

pub trait Bodies {
    type Error;
    fn attention(&mut self, visit: &Visit, sources: &[Row], messages: &[Row]) -> Result<Row, Self::Error>;
    fn mlp(&mut self, visit: &Visit, sources: &[Row], messages: &[Row]) -> Result<Row, Self::Error>;
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn isolated_visit_storage() {
        let s = Schedule::new(&InklingOrder::mini(), 4096).unwrap();
        assert_eq!(s.kv_rows, 73728);
        let mut rows = vec![None; s.kv_rows];
        let mut history = vec![None; s.history_floats];
        for v in &s.visits {
            for cell in &mut history[v.history_start..v.history_start + HISTORY] {
                assert!(cell.replace(v.index).is_none());
            }
            for t in 0..4096 {
                let slots = s.slots(v.index, t).unwrap();
                let prior = rows[slots.written].replace((v.index, t));
                assert_eq!(prior, t.checked_sub(slots.capacity).map(|p| (v.index, p)));
                assert_eq!(rows[slots.first], Some((v.index, t + 1 - slots.count)));
            }
        }
        assert!(rows.iter().all(Option::is_some));
        assert!(history.iter().all(Option::is_some));
        assert_eq!(s.slots(0, 4096), Err(CacheError::ContextFull));
        assert_eq!(s.slots(48, 0), Err(CacheError::InvalidLayout));
    }

    #[test]
    fn previous_pass_is_read_only_and_expires_before_tail() {
        struct Probe(usize);
        impl Bodies for Probe {
            type Error = ();
            fn attention(&mut self, v: &Visit, x: &[Row], m: &[Row]) -> Result<Row, ()> {
                assert_eq!(v.index, self.0);
                assert_eq!(x[0][0], -1.);
                if v.layer == 6 {
                    assert_eq!(x.len(), 2);
                }
                if v.layer == 18 {
                    assert_eq!(x.len(), 4);
                }
                match v.index {
                    18..30 => assert_eq!([m[0][0], m[1][0]], [18., 24.]),
                    30..42 => assert_eq!([m[0][0], m[1][0]], [30., 36.]),
                    _ => assert!(m.is_empty()),
                }
                Ok([if v.starts_block { v.index as f32 + 1. } else { 1. }; 2304])
            }
            fn mlp(&mut self, v: &Visit, x: &[Row], m: &[Row]) -> Result<Row, ()> {
                self.0 += 1;
                assert_eq!(m.len(), if v.uses_messages { 2 } else { 0 });
                if v.starts_block {
                    assert_eq!(x.last().unwrap()[0], v.index as f32 + 1.);
                }
                Ok([1.; 2304])
            }
        }
        let s = Schedule::new(&InklingOrder::mini(), 1).unwrap();
        let mut probe = Probe(0);
        let result = s.forward([-1.; 2304], &mut probe).unwrap();
        assert_eq!(probe.0, 48);
        assert_eq!(
            result.iter().map(|x| x[0]).collect::<Vec<_>>(),
            [-1., 12., 42., 48., 54.]
        );
    }
}
