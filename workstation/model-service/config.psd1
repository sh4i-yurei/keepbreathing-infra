@{
    Downloads = @{
        WinSW = @{ Name = 'WinSW-x64.exe'; Version = 'v2.14.0'; Url = 'https://github.com/winsw/winsw/releases/download/v2.14.0/WinSW-x64.exe'; Hash = '4ebd9dc3e817f80b2bd8c18f5bfe0d550241c1d08b57bd9694777a6e56a7b24f' }
        Swap = @{ Name = 'llama-swap_276_windows_amd64.zip'; Version = 'v276'; Url = 'https://github.com/mostlygeek/llama-swap/releases/download/v276/llama-swap_276_windows_amd64.zip'; Hash = 'b652ef527c50217e7b7eb87441d16b3a89d07ddcece3893e1bfe98a4f57bb27c' }
        Llama = @{ Name = 'llama-b12451-bin-win-cuda-13.5-x64.zip'; Version = 'b12451'; Url = 'https://github.com/ggml-org/llama.cpp/releases/download/b12451/llama-b12451-bin-win-cuda-13.5-x64.zip'; Hash = 'dba89c95447aa502bc065eea7ee603eded1f2805655e7c0cbb85ef76b7b5935c' }
        Cudart = @{ Name = 'cudart-llama-bin-win-cuda-13.5-x64.zip'; Version = 'b12451'; Url = 'https://github.com/ggml-org/llama.cpp/releases/download/b12451/cudart-llama-bin-win-cuda-13.5-x64.zip'; Hash = 'c2bf4cc202bfbaaa7a0b75f5082457c3811326947bb216059b72839d844e9cba' }
    }
    Models = @{
        embed = @{ Name = 'Qwen3-Embedding-0.6B-Q8_0.gguf'; Url = 'https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf'; Hash = '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439'; Context = 2048; Ttl = 600; ConcurrencyLimit = 10; Group = 'on-demand'; Flags = '--embedding --pooling last' }
        rerank = @{ Name = 'qwen3-reranker-0.6b-q8_0.gguf'; Url = 'https://huggingface.co/sabafallah/Qwen3-Reranker-0.6B-Q8_0-GGUF/resolve/7e954795881790ab209d99ce7a90ff3dbe480ecd/qwen3-reranker-0.6b-q8_0.gguf'; Hash = '22c9979ce4fbcdc5acdc310c6641c32797eff1aa980b8f7a2db8a8ea23429a48'; Context = 2048; Ttl = 600; ConcurrencyLimit = 10; Group = 'on-demand'; Flags = '--rerank' }
        gen = @{ Name = 'Qwen3-4B-Q4_K_M.gguf'; Url = 'https://huggingface.co/Qwen/Qwen3-4B-GGUF/resolve/bc640142c66e1fdd12af0bd68f40445458f3869b/Qwen3-4B-Q4_K_M.gguf'; Hash = '7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5'; Context = 16384; Ttl = 600; ConcurrencyLimit = 10; Group = 'on-demand'; Flags = '' }
    }
    Groups = @{ 'on-demand' = @{ Swap = $false; Exclusive = $false; Persistent = $false; Members = @('embed', 'rerank', 'gen') } }
    HealthCheckTimeout = 120
    ListenPort = 8410
    StartPort = 5800
    Publish = @{ Enabled = $false; HttpsPort = 443 }
}
