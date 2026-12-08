// GAPS.md, "An object that holds its own type". A linked list and a tree
// with parent links: each node refers to nodes of its own class.
// expected/gap_recursive.out is Java's output.

class Node {
    int value;
    Node next;
    Node(int value, Node next) { this.value = value; this.next = next; }
}

class TreeNode {
    String name;
    TreeNode parent;
    TreeNode(String name, TreeNode parent) { this.name = name; this.parent = parent; }

    String path() {
        return parent == null ? name : parent.path() + "/" + name;
    }
}

class Recursive {
    public static void main(String[] args) {
        Node list = new Node(1, new Node(2, new Node(3, null)));
        int sum = 0;
        for (Node n = list; n != null; n = n.next) sum += n.value;
        System.out.println("sum " + sum);                     // 6

        TreeNode root = new TreeNode("root", null);
        TreeNode usr = new TreeNode("usr", root);
        TreeNode bin = new TreeNode("bin", usr);
        System.out.println(bin.path());                       // root/usr/bin
    }
}
