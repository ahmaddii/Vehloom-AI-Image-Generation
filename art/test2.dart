bool test() {
  dynamic x = null;
  return x;
}
void main() {
  try {
    test();
  } catch (e) {
    print(e);
  }
}
