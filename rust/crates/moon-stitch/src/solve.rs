//! Small least-squares problems.

/// Solves the symmetric positive system `a x = b` (row-major, n×n) for each
/// column of b, by Cholesky. None if it isn't positive definite.
pub fn cholesky(mut a: Vec<f64>, mut b: Vec<Vec<f64>>) -> Option<Vec<Vec<f64>>> {
    let n = b.first()?.len();
    for j in 0..n {
        for k in 0..j {
            let f = a[j * n + k];
            if f != 0.0 {
                for i in j..n {
                    a[i * n + j] -= a[i * n + k] * f;
                }
            }
        }
        let d = a[j * n + j];
        if d.is_nan() || d <= 0.0 {
            return None;
        }
        let r = d.sqrt();
        for i in j..n {
            a[i * n + j] /= r;
        }
    }
    for x in &mut b {
        for i in 0..n {
            for k in 0..i {
                x[i] -= a[i * n + k] * x[k];
            }
            x[i] /= a[i * n + i];
        }
        for i in (0..n).rev() {
            for k in i + 1..n {
                x[i] -= a[k * n + i] * x[k];
            }
            x[i] /= a[i * n + i];
        }
    }
    Some(b)
}

/// Gathers weighted equations `Σ cᵢ xᵢ = r` into normal equations.
pub struct Normal {
    n: usize,
    a: Vec<f64>,
    b: Vec<f64>,
}

impl Normal {
    pub fn new(n: usize) -> Self {
        Self {
            n,
            a: vec![0.0; n * n],
            b: vec![0.0; n],
        }
    }

    pub fn add(&mut self, terms: &[(usize, f64)], r: f64, weight: f64) {
        for &(i, ci) in terms {
            self.b[i] += weight * ci * r;
            for &(j, cj) in terms {
                self.a[i * self.n + j] += weight * ci * cj;
            }
        }
    }

    pub fn solve(self) -> Option<Vec<f64>> {
        cholesky(self.a, vec![self.b])?.pop()
    }
}

pub fn median(v: &[f64]) -> f64 {
    if v.is_empty() {
        return 0.0;
    }
    let mut s = v.to_vec();
    s.sort_by(f64::total_cmp);
    let m = s.len() / 2;
    if s.len() % 2 == 1 {
        s[m]
    } else {
        (s[m - 1] + s[m]) / 2.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn solves_overdetermined_equations() {
        let mut n = Normal::new(2);
        for k in 0..5 {
            let x = f64::from(k);
            n.add(&[(0, 1.0), (1, x)], 3.0 - 2.0 * x, 1.0 + x);
        }
        let s = n.solve().unwrap();
        assert!((s[0] - 3.0).abs() < 1e-9 && (s[1] + 2.0).abs() < 1e-9);
        assert!(Normal::new(2).solve().is_none());
        assert_eq!(median(&[4.0, 1.0, 3.0, 2.0]), 2.5);
    }
}
