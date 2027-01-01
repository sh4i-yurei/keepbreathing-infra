@{
    Downloads = @{
        WinSW = @{ Name = 'WinSW-x64.exe'; Version = 'v2.14.0'; Url = 'https://github.com/winsw/winsw/releases/download/v2.14.0/WinSW-x64.exe'; Hash = '4ebd9dc3e817f80b2bd8c18f5bfe0d550241c1d08b57bd9694777a6e56a7b24f' }
        Swap = @{ Name = 'llama-swap_276_windows_amd64.zip'; Version = 'v276'; Url = 'https://github.com/mostlygeek/llama-swap/releases/download/v276/llama-swap_276_windows_amd64.zip'; Hash = 'b652ef527c50217e7b7eb87441d16b3a89d07ddcece3893e1bfe98a4f57bb27c' }
        Llama = @{ Name = 'llama-b12451-bin-win-cuda-13.5-x64.zip'; Version = 'b12451'; Url = 'https://github.com/ggml-org/llama.cpp/releases/download/b12451/llama-b12451-bin-win-cuda-13.5-x64.zip'; Hash = 'dba89c95447aa502bc065eea7ee603eded1f2805655e7c0cbb85ef76b7b5935c' }
        Cudart = @{ Name = 'cudart-llama-bin-win-cuda-13.5-x64.zip'; Version = 'b12451'; Url = 'https://github.com/ggml-org/llama.cpp/releases/download/b12451/cudart-llama-bin-win-cuda-13.5-x64.zip'; Hash = 'c2bf4cc202bfbaaa7a0b75f5082457c3811326947bb216059b72839d844e9cba' }
        Python = @{ Name = 'cpython-3.12.16+20261215-x86_64-pc-windows-msvc-install_only.tar.gz'; Version = '3.12.16'; Url = 'https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-x86_64-pc-windows-msvc-install_only.tar.gz'; Size = 47572318; Hash = 'b5bd28026facbca690b9bd546d98e638a1fa9351298de0896f0d31073c4e7a81' }
    }
    Models = @{
        embed = @{ Name = 'Qwen3-Embedding-0.6B-f16.gguf'; Url = 'https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-f16.gguf'; Size = 1197629632; Hash = '421a27e58d165478cc7acb984a688c2aa41404968b0203e7cd743ece44c54340'; Device = 'processor'; Check = 'embedding'; Context = 8192; Ttl = 0; ConcurrencyLimit = 10; Flags = '--embedding --pooling last -b 8192 -ub 8192 -t 6' }
        'embed-bulk' = @{ Name = 'Qwen3-Embedding-0.6B-Q8_0.gguf'; Url = 'https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/resolve/370f27d7550e0def9b39c1f16d3fbaa13aa67728/Qwen3-Embedding-0.6B-Q8_0.gguf'; Hash = '06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439'; Device = 'card'; Check = 'embedding'; Context = 8192; Ttl = 1800; ConcurrencyLimit = 10; Flags = '--embedding --pooling last -b 8192 -ub 8192' }
        rerank = @{ Name = 'qwen3-reranker-0.6b-q8_0.gguf'; Url = 'https://huggingface.co/sabafallah/Qwen3-Reranker-0.6B-Q8_0-GGUF/resolve/7e954795881790ab209d99ce7a90ff3dbe480ecd/qwen3-reranker-0.6b-q8_0.gguf'; Hash = '22c9979ce4fbcdc5acdc310c6641c32797eff1aa980b8f7a2db8a8ea23429a48'; Device = 'card'; Check = 'rerank'; Context = 2048; Ttl = 1800; ConcurrencyLimit = 10; Flags = '--rerank' }
        gen = @{ Name = 'Qwen3-4B-Q4_K_M.gguf'; Url = 'https://huggingface.co/Qwen/Qwen3-4B-GGUF/resolve/bc640142c66e1fdd12af0bd68f40445458f3869b/Qwen3-4B-Q4_K_M.gguf'; Hash = '7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5'; Device = 'card'; Check = 'chat'; Context = 16384; Ttl = 1800; ConcurrencyLimit = 10; Flags = '' }
    }
    Groups = @{ card = @{ Swap = $true; Exclusive = $false; Persistent = $false; Members = @('embed-bulk', 'rerank', 'gen', 'gliner', 'minicheck') }; processor = @{ Swap = $false; Exclusive = $false; Persistent = $true; Members = @('embed') } }
    # Each service runs from its own environment, built from its lock file; the Hugging Face files are pinned by commit, size and hash.
    Services = @{
        gliner = @{ Lock = 'requirements\gliner.txt'; Ttl = 1800; ConcurrencyLimit = 10; HfFiles = @(
            @{ Repo = 'urchade/gliner_multi-v2.1'; Commit = '443d26d654e0324125a96bebd8e796c14ff2efe6'; Path = 'gliner_config.json'; Size = 477; Hash = 'e25f61d91620df84aae8076811ee592e926e94d341b82e7bc1be359718f83017' }
            @{ Repo = 'urchade/gliner_multi-v2.1'; Commit = '443d26d654e0324125a96bebd8e796c14ff2efe6'; Path = 'model.safetensors'; Size = 1155830112; Hash = '2100142f31627531497850659dcb3821c99d5e71c08a8e01a98e4b11ef32a199' }
            @{ Repo = 'microsoft/mdeberta-v3-base'; Commit = 'a0484667b22365f84929a935b5e50a51f71f159d'; Path = 'config.json'; Size = 579; Hash = 'bcffcd343dc5efa5ef2d5a58d2b405eed108f01cc45b48d0a907b333ec41801f' }
            @{ Repo = 'microsoft/mdeberta-v3-base'; Commit = 'a0484667b22365f84929a935b5e50a51f71f159d'; Path = 'tokenizer_config.json'; Size = 52; Hash = '3f3978e0c036f2c2588cac34a6047cbb0af0b0dc1814254e291028529805496d' }
            @{ Repo = 'microsoft/mdeberta-v3-base'; Commit = 'a0484667b22365f84929a935b5e50a51f71f159d'; Path = 'spm.model'; Size = 4305025; Hash = '13c8d666d62a7bc4ac8f040aab68e942c861f93303156cc28f5c7e885d86d6e3' }
        ) }
        minicheck = @{ Lock = 'requirements\minicheck.txt'; Ttl = 1800; ConcurrencyLimit = 10; HfFiles = @(
            @{ Repo = 'lytang/MiniCheck-Flan-T5-Large'; Commit = 'c3f6482d13e7cc81748e853723befc286f29d949'; Path = 'model.safetensors'; Size = 3132668896; Hash = 'c49405f4b15c581e457f0992c7a304e1e910bb48ad832b830bca4c14fa962b88' }
            @{ Repo = 'lytang/MiniCheck-Flan-T5-Large'; Commit = 'c3f6482d13e7cc81748e853723befc286f29d949'; Path = 'config.json'; Size = 826; Hash = 'd8e91aa8739d845d2572fa8db9cb6523d06208c14fedb8f7623f49283a305653' }
            @{ Repo = 'lytang/MiniCheck-Flan-T5-Large'; Commit = 'c3f6482d13e7cc81748e853723befc286f29d949'; Path = 'generation_config.json'; Size = 112; Hash = '3c4ec6a75c47200afbecd413ee6719007f701821d07b6c11a6c30237d3f9c854' }
            @{ Repo = 'lytang/MiniCheck-Flan-T5-Large'; Commit = 'c3f6482d13e7cc81748e853723befc286f29d949'; Path = 'added_tokens.json'; Size = 2634; Hash = '4b1c1345a66fdd00264819c5adfc3142debfbd3b03767a04f95a39ac2277ca21' }
            @{ Repo = 'lytang/MiniCheck-Flan-T5-Large'; Commit = 'c3f6482d13e7cc81748e853723befc286f29d949'; Path = 'special_tokens_map.json'; Size = 2239; Hash = '47389dd56434a0d7d32f736ba34e895b331461980af760e955b62d5c39912626' }
            @{ Repo = 'lytang/MiniCheck-Flan-T5-Large'; Commit = 'c3f6482d13e7cc81748e853723befc286f29d949'; Path = 'spiece.model'; Size = 791656; Hash = 'd60acb128cf7b7f2536e8f38a5b18a05535c9e14c7a355904270e15b0945ea86' }
            @{ Repo = 'lytang/MiniCheck-Flan-T5-Large'; Commit = 'c3f6482d13e7cc81748e853723befc286f29d949'; Path = 'tokenizer.json'; Size = 2422290; Hash = 'ece24e1e7d9b5a26f4e68a9519b6ea1451474811b52a9da419c9145f1f458fc0' }
            @{ Repo = 'lytang/MiniCheck-Flan-T5-Large'; Commit = 'c3f6482d13e7cc81748e853723befc286f29d949'; Path = 'tokenizer_config.json'; Size = 20917; Hash = '284a01dc7b81f159449b96cd0d8814f6da64bbdb59833fe3b8398ea36a860550' }
            )
            Sources = @(
            @{ Name = '__init__.py'; Url = 'https://raw.githubusercontent.com/Liyan06/MiniCheck/b58b9fa69acbd1015ec970fa65dd752413a053d2/minicheck/__init__.py'; Size = 104; Hash = 'ff0900992ed9b097c7b2b99275de454775a4ab0a15bfa39062faf6d59e747642' }
            @{ Name = 'inference.py'; Url = 'https://raw.githubusercontent.com/Liyan06/MiniCheck/b58b9fa69acbd1015ec970fa65dd752413a053d2/minicheck/inference.py'; Size = 21084; Hash = '325292ec98f0e0902ada035d0e0d0395017082bd1b12a7a8e63e2d15df012d5a' }
            @{ Name = 'minicheck.py'; Url = 'https://raw.githubusercontent.com/Liyan06/MiniCheck/b58b9fa69acbd1015ec970fa65dd752413a053d2/minicheck/minicheck.py'; Size = 7477; Hash = 'bf1f7e7dc0d4eec7633c61d9c23eee720feea8422fe757394acc678155eed9b6' }
            @{ Name = 'utils.py'; Url = 'https://raw.githubusercontent.com/Liyan06/MiniCheck/b58b9fa69acbd1015ec970fa65dd752413a053d2/minicheck/utils.py'; Size = 421; Hash = 'd18d28c6ddc0a38d4186841304f3f164b72942a91fe3e13664b0965cba2c2d65' }
            )
            Nltk = @{ Name = 'punkt_tab.zip'; Url = 'https://raw.githubusercontent.com/nltk/nltk_data/4f15a3d89eefe9748ec1c05be495d91289197155/packages/tokenizers/punkt_tab.zip'; Size = 4319076; Hash = 'e57f64187974277726a3417ca6f181ec5403676c717672eef6a748a7b20e0106' }
        }
    }
    HealthCheckTimeout = 900
    ListenPort = 8410
    StartPort = 5800
    Publish = @{ Enabled = $true; HttpsPort = 443; Paths = @{ '/bulk/v1/models' = '/v1/models'; '/bulk/v1/embeddings' = '/upstream/embed-bulk/v1/embeddings' } }
}
