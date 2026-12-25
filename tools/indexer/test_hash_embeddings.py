import sys
from hash_embeddings import compute_embedding_b64, compute_embedding_bytes

def test_vector_matches():
    title = "Inception"
    genres = "Action, Sci-Fi"
    synopsis = "A thief who steals corporate secrets"

    b64 = compute_embedding_b64(title, synopsis=synopsis, genres=genres)
    raw = compute_embedding_bytes(title, synopsis=synopsis, genres=genres)

    assert len(raw) == 256, f"Expected 256 bytes, got {len(raw)}"
    
    # Rust fensy-cli output for:
    # fensy-cli embed --title "Inception" --genres "Action, Sci-Fi" --synopsis "A thief who steals corporate secrets"
    expected_b64 = "AAAAAB69vj0AAAAAnaBVPQAAAABhhIW+fVH+PQAAAAD5RM++AAAAAAAAAAAAAAAATodePtgFMr4AAAAAfVH+vQAAAAAAAAAAnaBVvUyXmL0AAAAA8eJkPgAAAAAAAAAAAAAAAAAAAAB9Uf49AAAAAAAAAAAAAAAA2AUyPpFOpb7YBTI+AAAAAAAAAAAAAAAAAAAAANgFsr3YBbK97vKePgAAAABMl5g9AAAAAAAAAABMl5g9AAAAANgFsj0AAAAAu/eJPgAAAAAAAAAAYYQFvgAAAADu8p6+AAAAAAAAAADYBTI+AAAAAB69Pj4AAAAAAAAAAD4MFr4AAAAA2AWyPQ=="
    
    print(f"Computed b64: {b64}")
    print(f"Expected b64: {expected_b64}")
    assert b64 == expected_b64, "Python vector does not match Rust vector!"
    print("MATCH SUCCESSFUL! 100% vector parity between Python and Rust.")

if __name__ == "__main__":
    test_vector_matches()
