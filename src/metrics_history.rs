use std::{
    collections::VecDeque,
    time::{SystemTime, UNIX_EPOCH},
};

use crate::metrics::Reading;

const MINUTES: usize = 24 * 60;
const SIGNAL_COUNT: usize = 9;

#[derive(Clone, serde::Deserialize, serde::Serialize)]
struct Minute {
    timestamp: u64,
    sums: [f64; SIGNAL_COUNT],
    counts: [u16; SIGNAL_COUNT],
}

#[derive(Default, serde::Deserialize, serde::Serialize)]
pub struct History {
    minutes: VecDeque<Minute>,
}

impl History {
    pub fn record(&mut self, reading: Reading) {
        let timestamp = reading.timestamp / 60 * 60;
        if self
            .minutes
            .back()
            .is_some_and(|minute| minute.timestamp > timestamp)
        {
            while self
                .minutes
                .back()
                .is_some_and(|minute| minute.timestamp > timestamp)
            {
                self.minutes.pop_back();
            }
        }
        if self
            .minutes
            .back()
            .is_none_or(|minute| minute.timestamp != timestamp)
        {
            self.minutes.push_back(Minute {
                timestamp,
                sums: [0.; SIGNAL_COUNT],
                counts: [0; SIGNAL_COUNT],
            });
        }
        if let Some(bucket) = self.minutes.back_mut() {
            for (index, value) in reading.signals().into_iter().enumerate() {
                if let Some(value) = value.filter(|value| value.is_finite())
                    && bucket.counts[index] < u16::MAX
                {
                    bucket.sums[index] += value;
                    bucket.counts[index] += 1;
                }
            }
        }
        self.trim(timestamp);
    }

    fn trim(&mut self, now: u64) {
        let oldest = now.saturating_sub((MINUTES as u64 - 1) * 60);
        while self
            .minutes
            .front()
            .is_some_and(|point| point.timestamp < oldest)
            || self.minutes.len() > MINUTES
        {
            self.minutes.pop_front();
        }
    }

    pub fn readings(&self) -> Vec<Reading> {
        self.minutes
            .iter()
            .map(|minute| {
                let values = std::array::from_fn(|index| {
                    let count = minute.counts[index];
                    (count != 0).then_some(minute.sums[index] / f64::from(count))
                });
                Reading::from_signals(minute.timestamp, values)
            })
            .collect()
    }

    pub fn load(store: &crate::store::Store) -> Self {
        let mut history = crate::store::read_json::<Self>(&store.data.join("metrics-history.json"))
            .unwrap_or_default();
        let now = timestamp();
        history.minutes.retain(|minute| minute.timestamp <= now);
        history.trim(now / 60 * 60);
        history
    }

    pub fn save(&self, store: &crate::store::Store) -> anyhow::Result<()> {
        crate::store::write_json(&store.data.join("metrics-history.json"), self)
    }
}

pub fn timestamp() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn averages_only_available_samples_and_expires_old_minutes() {
        let mut history = History::default();
        for disk_read in [Some(0.), None, Some(20.)] {
            history.record(Reading {
                timestamp: 121,
                disk_read,
                ..Reading::default()
            });
        }
        let points = history.readings();
        assert_eq!(points.len(), 1);
        assert_eq!(points[0].disk_read, Some(10.));
        assert_eq!(points[0].disk_write, None);
        history.record(Reading {
            timestamp: 24 * 3600 + 120,
            ..Reading::default()
        });
        assert_eq!(history.readings().len(), 1);
    }
}
