## Summary
-

## Type of Change
- [ ] ✨ New feature (`enhancement`)
- [ ] 🐛 Bug fix (`bug`)
- [ ] 🔒 Security (`security`)
- [ ] ⚡ Performance / refactoring (`performance`)

## Verification Checklist
- [ ] `swift test --package-path Packages/FoldedCore` passes
- [ ] `xcodebuild ... FoldedCloudTests test` passes
- [ ] `(cd FormalVerification && lake build)` passes with zero `sorry`
- [ ] `Config/Secrets.xcconfig` is not included in the commit
