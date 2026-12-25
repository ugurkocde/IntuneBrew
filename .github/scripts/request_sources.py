"""Source identities and package recipes supported by app request fulfillment."""
FORMULA_RECIPES = {"azure-cli": "azure-cli-universal-v1", "git-gui": "git-gui-tcltk-v1"}
FORMULA_NAMES = {"azure-cli": "Azure CLI", "git-gui": "Git GUI"}
FORMULA_PUBLISHERS = {"azure-cli": "Microsoft", "git-gui": "Git project"}
# Distinct deployment names keep casks with overlapping names in separate catalog files.
CASK_NAMES = {
    "powershell@preview": "PowerShell Preview",
    "codex": "Codex CLI",
    "helium-browser": "Helium Browser",
}
CASK_RECIPES = {"logi-options+": "logi-options-silent-v1"}


def source_token(data):
    return data.get("homebrew_cask") or data.get("homebrew_formula") or data.get("custom_source")


def required_recipe(token):
    return FORMULA_RECIPES.get(token) or CASK_RECIPES.get(token)


def fulfilled_recipe(data):
    expected = required_recipe(source_token(data))
    return not expected or (data.get("packaging_recipe") == expected and data.get("type") == "app")


# Keep these apps out of the catalog and withdrawal listings.
EXCLUDED_CASKS = {"superduper": "SuperDuper!"}


def is_excluded(value):
    return isinstance(value, str) and (
        value.casefold() in EXCLUDED_CASKS
        or any(value.casefold() == name.casefold() for name in EXCLUDED_CASKS.values())
    )


def excluded_app(stem, data):
    return is_excluded(stem) or any(is_excluded(data.get(key)) for key in (
        'homebrew_cask', 'homebrew_formula', 'custom_source', 'name'))
