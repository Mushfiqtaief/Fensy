class CategoryItem {
  final String id;
  final String name;
  final String? parentId;
  final List<CategoryItem> children;

  const CategoryItem({
    required this.id,
    required this.name,
    this.parentId,
    this.children = const [],
  });

  CategoryItem copyWith({
    String? id,
    String? name,
    String? parentId,
    List<CategoryItem>? children,
  }) {
    return CategoryItem(
      id: id ?? this.id,
      name: name ?? this.name,
      parentId: parentId ?? this.parentId,
      children: children ?? this.children,
    );
  }
}
