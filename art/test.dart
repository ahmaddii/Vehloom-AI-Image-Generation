void main() {
  dynamic x = null;
  try {
    bool result = x as bool;
  } catch (e) {
    print(e);
  }
}
