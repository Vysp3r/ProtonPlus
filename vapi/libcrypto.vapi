namespace ProtonPlus.Services {
    [Compact]
    [CCode (cname = "const EVP_MD", cheader_filename = "openssl/evp.h")]
    internal class StorageDigestAlgorithm {}

    [Compact]
    [CCode (cname = "EVP_MD_CTX", free_function = "EVP_MD_CTX_free", cheader_filename = "openssl/evp.h")]
    internal class StorageDigest {
        [CCode (cname = "EVP_MD_CTX_new")]
        public static StorageDigest? create ();
        [CCode (cname = "EVP_sha256")]
        public static unowned StorageDigestAlgorithm sha256 ();
        [CCode (cname = "EVP_DigestInit_ex")]
        public int init (StorageDigestAlgorithm algorithm, void* engine);
        [CCode (cname = "EVP_DigestUpdate")]
        public int update ([CCode (array_length = false)] uint8[] data, size_t length);
        [CCode (cname = "EVP_DigestFinal_ex")]
        public int finish ([CCode (array_length = false)] uint8[] digest, out uint length);
    }
}
