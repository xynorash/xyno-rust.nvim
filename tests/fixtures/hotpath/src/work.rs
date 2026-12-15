#[inline(never)]
pub fn spin(n: u64) -> u64 {
    let mut x = n;
    for i in 0..60_000u64 {
        x = x.wrapping_mul(31).wrapping_add(i ^ (x >> 3));
    }
    x
}

#[inline(never)]
pub fn fib(n: u64) -> u64 {
    if n < 2 {
        n
    } else {
        fib(n - 1) + fib(n - 2)
    }
}
