mod work;

fn main() {
    let mut acc = 0u64;
    for i in 0..6_000u64 {
        acc = acc.wrapping_add(work::spin(i));
        acc = acc.wrapping_add(work::fib(i % 21));
    }
    println!("{acc}");
}
