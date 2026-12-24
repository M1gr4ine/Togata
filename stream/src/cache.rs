use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::hash::Hash;
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, Instant};

use anyhow::{Result, ensure};
use futures_util::future::{BoxFuture, FutureExt, Shared};
use tokio::sync::Semaphore;

use crate::Failure;

type Output<V> = std::result::Result<Arc<V>, Failure>;
type Load<V> = Shared<BoxFuture<'static, Output<V>>>;

#[derive(Clone)]
pub enum Ticket<V> {
    Ready(Arc<V>),
    Pending(Arc<Load<V>>),
}

impl<V> Ticket<V> {
    pub async fn get(self) -> Result<Arc<V>> {
        match self {
            Self::Ready(value) => Ok(value),
            Self::Pending(future) => Ok(future.as_ref().clone().await?),
        }
    }
}

struct Entry<K, V> {
    key: K,
    value: Arc<V>,
    expires: Instant,
    weight: usize,
}

struct Entries<K, V> {
    pending: HashMap<K, Weak<Load<V>>>,
    ready: VecDeque<Entry<K, V>>,
    weight: usize,
}

pub struct Cache<K, V> {
    entries: Mutex<Entries<K, V>>,
    permits: Semaphore,
    count: usize,
    max_weight: usize,
    ttl: Duration,
    weight: fn(&V) -> usize,
}

impl<K, V> Cache<K, V>
where
    K: Clone + Eq + Hash + Send + 'static,
    V: Send + Sync + 'static,
{
    pub fn new(
        parallel: usize,
        count: usize,
        max_weight: usize,
        ttl: Duration,
        weight: fn(&V) -> usize,
    ) -> Arc<Self> {
        Arc::new(Self {
            entries: Mutex::new(Entries {
                pending: HashMap::new(),
                ready: VecDeque::new(),
                weight: 0,
            }),
            permits: Semaphore::new(parallel),
            count,
            max_weight,
            ttl,
            weight,
        })
    }

    pub fn load<F, R>(self: &Arc<Self>, key: K, loader: F) -> Result<Ticket<V>>
    where
        F: FnOnce() -> R + Send + 'static,
        R: Future<Output = Result<V>> + Send + 'static,
    {
        let mut state = self.entries.lock().unwrap();
        let now = Instant::now();
        let mut expired = 0;
        state.ready.retain(|entry| {
            if entry.expires <= now {
                expired += entry.weight;
                return false;
            }
            true
        });
        state.weight -= expired;
        if let Some(at) = state.ready.iter().position(|entry| entry.key == key) {
            let entry = state.ready.remove(at).unwrap();
            let result = Ticket::Ready(entry.value.clone());
            state.ready.push_back(entry);
            return Ok(result);
        }
        if let Some(current) = state.pending.get(&key).and_then(Weak::upgrade) {
            return Ok(Ticket::Pending(current));
        }
        state.pending.retain(|_, task| task.strong_count() != 0);
        ensure!(state.pending.len() < 24, "待处理媒体任务过多。");
        let cache = self.clone();
        let job_key = key.clone();
        let work = async move {
            let _permit = cache
                .permits
                .acquire()
                .await
                .expect("media cache semaphore stays open");
            let result = loader().await.map(Arc::new).map_err(Failure::classify);
            let mut state = cache.entries.lock().unwrap();
            state.pending.remove(&job_key);
            if let Ok(value) = &result {
                let weight = (cache.weight)(value);
                if cache.count > 0 && weight <= cache.max_weight {
                    state.weight += weight;
                    state.ready.push_back(Entry {
                        key: job_key,
                        value: value.clone(),
                        expires: Instant::now() + cache.ttl,
                        weight,
                    });
                    while state.ready.len() > cache.count || state.weight > cache.max_weight {
                        state.weight -= state.ready.pop_front().unwrap().weight;
                    }
                }
            }
            result
        }
        .boxed()
        .shared();
        let work = Arc::new(work);
        state.pending.insert(key, Arc::downgrade(&work));
        Ok(Ticket::Pending(work))
    }

    pub fn invalidate(&self, key: &K, value: &Arc<V>) {
        let mut state = self.entries.lock().unwrap();
        if let Some(at) = state
            .ready
            .iter()
            .position(|entry| &entry.key == key && Arc::ptr_eq(&entry.value, value))
        {
            let old = state.ready.remove(at).unwrap();
            state.weight -= old.weight;
        }
    }

    pub fn join(&self, key: &K) -> Option<Ticket<V>> {
        let state = self.entries.lock().unwrap();
        state
            .pending
            .get(key)
            .and_then(Weak::upgrade)
            .map(Ticket::Pending)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[tokio::test]
    async fn merges_same_key_without_one_waiter_owning_the_download() {
        let cache = Cache::new(1, 4, 4, Duration::from_secs(1), |_: &u8| 1);
        let fetched = Arc::new(AtomicUsize::new(0));
        let loader = {
            let fetched = fetched.clone();
            move || async move {
                fetched.fetch_add(1, Ordering::SeqCst);
                tokio::time::sleep(Duration::from_millis(35)).await;
                Ok(42)
            }
        };
        let first = cache.load(1, loader).unwrap();
        let second = cache
            .load(1, || async { panic!("duplicate upstream request") })
            .unwrap();
        let task = tokio::spawn(first.get());
        tokio::task::yield_now().await;
        task.abort();
        assert_eq!(*second.get().await.unwrap(), 42);
        assert_eq!(fetched.load(Ordering::SeqCst), 1);
        assert_eq!(
            *cache
                .load(1, || async { panic!("cached result not reused") })
                .unwrap()
                .get()
                .await
                .unwrap(),
            42
        );
    }
}
