const std = @import("std");
const disassembleChunk = @import("debug.zig").disassembleChunk;
const ByteCode = @import("bytecode.zig");
const OpCode = ByteCode.OpCode;
const Value = ByteCode.Value;
const VirtualMachine = @import("vm.zig");
const Scanner = @import("scanner.zig");
const Token = Scanner.Token;
const TokenType = Scanner.TokenType;
const ErrorContext = @import("error_context.zig");

const Compiler = @This();
previous: Token = .empty,
current: Token = .empty,
panicMode: bool = false,
allocator: std.mem.Allocator,
compilingChunk: *ByteCode,
scanner: *Scanner,
errors: *ErrorContext,
identifiers: std.StringHashMapUnmanaged(usize),
scope: Scope,

pub const CompilerError = error{ OutOfMemory, InvalidCharacter };

const Precedence = enum(u8) {
    NONE,
    ASSIGNEMENT,
    OR,
    AND,
    EQUALITY,
    COMPARISON,
    TERM,
    FACTOR,
    UNARY,
    CALL,
    PRIMARY,
};

const ParseFn = *const fn (self: *Compiler, canAssign: bool) CompilerError!void;
const ParseRule = struct {
    prefix: ?ParseFn,
    infix: ?ParseFn,
    precedence: Precedence,
};
const rules: std.EnumArray(TokenType, ParseRule) = .init(.{
    .LEFT_PAREN = .{ .prefix = grouping, .infix = null, .precedence = .NONE },
    .RIGHT_PAREN = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .LEFT_BRACE = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .RIGHT_BRACE = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .COMMA = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .DOT = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .MINUS = .{ .prefix = unary, .infix = binary, .precedence = .TERM },
    .PLUS = .{ .prefix = null, .infix = binary, .precedence = .TERM },
    .SEMICOLON = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .STAR = .{ .prefix = null, .infix = binary, .precedence = .FACTOR },
    .SLASH = .{ .prefix = null, .infix = binary, .precedence = .FACTOR },
    .BANG = .{ .prefix = unary, .infix = null, .precedence = .NONE },
    .BANG_EQUAL = .{ .prefix = null, .infix = binary, .precedence = .EQUALITY },
    .EQUAL = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .EQUAL_EQUAL = .{ .prefix = null, .infix = binary, .precedence = .EQUALITY },
    .GREATER = .{ .prefix = null, .infix = binary, .precedence = .COMPARISON },
    .GREATER_EQUAL = .{ .prefix = null, .infix = binary, .precedence = .COMPARISON },
    .LESS = .{ .prefix = null, .infix = binary, .precedence = .COMPARISON },
    .LESS_EQUAL = .{ .prefix = null, .infix = binary, .precedence = .COMPARISON },
    .IDENTIFIER = .{ .prefix = variable, .infix = null, .precedence = .NONE },
    .STRING = .{ .prefix = string, .infix = null, .precedence = .NONE },
    .NUMBER = .{ .prefix = number, .infix = null, .precedence = .NONE },
    .AND = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .CLASS = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .ELSE = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .FALSE = .{ .prefix = literal, .infix = null, .precedence = .NONE },
    .FOR = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .FUN = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .IF = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .NIL = .{ .prefix = literal, .infix = null, .precedence = .NONE },
    .OR = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .PRINT = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .RETURN = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .SUPER = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .THIS = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .TRUE = .{ .prefix = literal, .infix = null, .precedence = .NONE },
    .VAR = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .WHILE = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .ERROR = .{ .prefix = null, .infix = null, .precedence = .NONE },
    .EOF = .{ .prefix = null, .infix = null, .precedence = .NONE },
});
const Local = struct {
    name: Token,
    depth: usize,
    initialized: bool,
    pub const empty: Local = .{ .name = .empty, .depth = 0, .initialized = false };
};
const Scope = struct {
    locals: [std.math.maxInt(u8) + 1]Local,
    localCount: u8,
    depth: usize,

    pub const empty: Scope = .{
        .locals = @splat(.empty),
        .localCount = 0,
        .depth = 0,
    };
    pub fn find(self: Scope, name: []const u8) ?u8 {
        if (self.localCount == 0) return null;
        var localIndex = self.localCount;
        while (localIndex >= 0) {
            localIndex -= 1;
            const local = self.locals[localIndex];
            if (std.mem.eql(u8, name, local.name.lexeme)) {
                return localIndex;
            }
        }
        return null;
    }
    pub fn findAtTop(self: Scope, name: []const u8) ?u8 {
        if (self.localCount == 0) return null;
        var localIndex = self.localCount;
        while (localIndex >= 0) {
            localIndex -= 1;
            const local = self.locals[localIndex];
            if (local.depth < self.depth) {
                break;
            }
            if (std.mem.eql(u8, name, local.name.lexeme)) {
                return localIndex;
            }
        }

        return null;
    }
};

pub fn deinit(self: *Compiler) void {
    self.identifiers.deinit(self.allocator);
}

pub fn compile(self: *Compiler) !void {
    try self.advance();

    while (!try self.match(TokenType.EOF)) {
        try self.declaration();
    }

    try self.end();
}

fn declaration(self: *Compiler) CompilerError!void {
    if (try self.match(.VAR)) {
        try self.varDeclaration();
    } else {
        try self.statement();
    }
    if (self.panicMode) try self.synchronize();
}

fn statement(self: *Compiler) CompilerError!void {
    if (try self.match(.PRINT)) {
        try self.printStatement();
    } else if (try self.match(.LEFT_BRACE)) {
        self.beginScope();
        try self.block();
        try self.endScope();
    } else {
        try self.expressionStatement();
    }
}

fn advance(self: *Compiler) !void {
    self.previous = self.current;
    while (true) {
        self.current = self.scanner.getToken();
        if (!self.check(.ERROR)) break;

        try self.errorAt(&self.current, self.current.lexeme);
    }
}

fn consume(self: *Compiler, tokenType: TokenType, message: []const u8) !void {
    if (self.check(tokenType)) {
        try self.advance();
        return;
    }

    try self.errorAt(&self.current, message);
}

inline fn check(self: *Compiler, tokenType: TokenType) bool {
    return self.current.type == tokenType;
}

fn currentChunk(self: *Compiler) *ByteCode {
    return self.compilingChunk;
}

fn emitConstant(self: *Compiler, value: Value) !void {
    try self.currentChunk().addConstant(value, self.previous.line);
}

fn emitOpCode(self: *Compiler, opCode: OpCode) !void {
    try self.currentChunk().addOpCode(opCode, self.previous.line);
}

fn end(self: *Compiler) !void {
    try self.emitOpCode(OpCode.OP_RETURN);
}

fn beginScope(self: *Compiler) void {
    self.scope.depth += 1;
}
fn endScope(self: *Compiler) !void {
    self.scope.depth -= 1;

    while (self.scope.localCount > 0 and self.scope.depth < self.scope.locals[self.scope.localCount - 1].depth) : (self.scope.localCount -= 1) {
        try self.emitOpCode(.OP_POP);
    }
}
fn errorAt(self: *Compiler, token: *Token, message: []const u8) !void {
    if (self.panicMode) return;
    self.panicMode = true;
    try self.errors.append("[line {d}] Error", .{token.line});
    if (token.type == TokenType.EOF) {
        try self.errors.append(" at end", .{});
    } else if (token.type != TokenType.ERROR) {
        try self.errors.append(" at '{s}'", .{token.lexeme});
    }
    try self.errors.append(": {s}\n", .{message});
}
fn expression(self: *Compiler) !void {
    try self.parsePrecedence(.ASSIGNEMENT);
}

fn block(self: *Compiler) CompilerError!void {
    while (!self.check(.RIGHT_BRACE) and !self.check(.EOF)) {
        try self.declaration();
    }
    try self.consume(.RIGHT_BRACE, "Expect '}' after block.");
}

fn varDeclaration(self: *Compiler) !void {
    const constantIndex: usize = try self.parseVariable("Expect a variable name.");

    if (try self.match(.EQUAL)) {
        try self.expression();
    } else {
        try self.emitOpCode(.OP_NIL);
    }

    try self.consume(.SEMICOLON, "Expect ';' after variable declaration.");

    try self.defineVariable(constantIndex);
}
fn expressionStatement(self: *Compiler) !void {
    try self.expression();
    try self.consume(.SEMICOLON, "Expect ';' after value.");
    try self.emitOpCode(OpCode.OP_POP);
}
fn printStatement(self: *Compiler) !void {
    try self.expression();
    try self.consume(.SEMICOLON, "Expect ';' after value.");
    try self.emitOpCode(OpCode.OP_PRINT);
}

fn synchronize(self: *Compiler) !void {
    self.panicMode = false;
    while (!self.check(.EOF)) {
        if (self.previous.type == .SEMICOLON) return;
        switch (self.current.type) {
            .CLASS,
            .FUN,
            .VAR,
            .FOR,
            .IF,
            .WHILE,
            .PRINT,
            .RETURN,
            => return,
            else => {},
        }
        try self.advance();
    }
}

fn match(self: *Compiler, tokenType: TokenType) !bool {
    if (!self.check(tokenType)) {
        return false;
    }
    try self.advance();
    return true;
}
fn number(self: *Compiler, canAssign: bool) CompilerError!void {
    _ = canAssign;
    const value = try std.fmt.parseFloat(f64, self.previous.lexeme);
    try self.emitConstant(.{ .number = value });
}
fn string(self: *Compiler, canAssign: bool) CompilerError!void {
    _ = canAssign;
    const object = try self.allocator.create(ByteCode.Object);
    object.value.string = self.previous.lexeme[1 .. self.previous.lexeme.len - 1];
    object.hash = ByteCode.Object.hashString(self.previous.lexeme[1 .. self.previous.lexeme.len - 1]);
    try self.emitConstant(.{ .object = object });
}

fn variable(self: *Compiler, canAssign: bool) CompilerError!void {
    try self.namedVariable(canAssign);
}
fn namedVariable(self: *Compiler, canAssign: bool) !void {
    const local = try self.resolveLocal();
    if (local) |localIndex| {
        if (canAssign and try self.match(.EQUAL)) {
            try self.expression();
            try self.currentChunk().addLocalSet(localIndex, self.previous.line);
        } else {
            try self.currentChunk().addLocalGet(localIndex, self.previous.line);
        }
    } else {
        const constantIndex = try self.identifierConstant();
        if (canAssign and try self.match(.EQUAL)) {
            try self.expression();
            try self.currentChunk().addGlobalSet(constantIndex, self.previous.line);
        } else {
            try self.currentChunk().addGlobalGet(constantIndex, self.previous.line);
        }
    }
}
fn literal(self: *Compiler, canAssign: bool) CompilerError!void {
    _ = canAssign;
    switch (self.previous.type) {
        .TRUE => try self.emitOpCode(.OP_TRUE),
        .FALSE => try self.emitOpCode(.OP_FALSE),
        .NIL => try self.emitOpCode(.OP_NIL),
        else => unreachable,
    }
}
fn grouping(self: *Compiler, canAssign: bool) CompilerError!void {
    _ = canAssign;
    try self.expression();
    try self.consume(TokenType.RIGHT_PAREN, "Expect ')' after expression.");
}
fn unary(self: *Compiler, canAssign: bool) CompilerError!void {
    _ = canAssign;
    const operatorType = self.previous.type;

    try self.parsePrecedence(.UNARY);

    switch (operatorType) {
        TokenType.BANG => try self.emitOpCode(.OP_NOT),
        TokenType.MINUS => try self.emitOpCode(.OP_NEGATE),
        else => unreachable,
    }
}

fn binary(self: *Compiler, canAssign: bool) CompilerError!void {
    _ = canAssign;
    const operatorType = self.previous.type;
    const rule = rules.get(operatorType);

    try self.parsePrecedence(@fromBackingInt(@backingInt(rule.precedence) + 1));

    switch (operatorType) {
        TokenType.BANG_EQUAL => {
            try self.emitOpCode(.OP_EQUAL);
            try self.emitOpCode(.OP_NOT);
        },
        TokenType.EQUAL_EQUAL => try self.emitOpCode(.OP_EQUAL),
        TokenType.GREATER => try self.emitOpCode(.OP_GREATER),
        TokenType.GREATER_EQUAL => {
            try self.emitOpCode(.OP_LESS);
            try self.emitOpCode(.OP_NOT);
        },
        TokenType.LESS => try self.emitOpCode(.OP_LESS),
        TokenType.LESS_EQUAL => {
            try self.emitOpCode(.OP_GREATER);
            try self.emitOpCode(.OP_NOT);
        },
        TokenType.PLUS => try self.emitOpCode(.OP_ADD),
        TokenType.MINUS => try self.emitOpCode(.OP_SUBTRACT),
        TokenType.STAR => try self.emitOpCode(.OP_MULTIPLY),
        TokenType.SLASH => try self.emitOpCode(.OP_DIVIDE),
        else => unreachable,
    }
}

fn parsePrecedence(self: *Compiler, precedence: Precedence) !void {
    try self.advance();
    const prefixRule = rules.get(self.previous.type).prefix;
    const canAssign = @backingInt(precedence) <= @backingInt(Precedence.ASSIGNEMENT);
    if (prefixRule) |rule| {
        try rule(self, canAssign);
    } else {
        try self.errorAt(&self.previous, "Expect expression.");
        return;
    }

    while (@backingInt(precedence) <= @backingInt(rules.get(self.current.type).precedence)) {
        try self.advance();
        const infixRule = rules.get(self.previous.type).infix;
        try infixRule.?(self, canAssign);
    }
    if (canAssign and try self.match(.EQUAL)) {
        try self.errorAt(&self.previous, "Invalid assignement target.");
    }
}

fn parseVariable(self: *Compiler, errorMessage: []const u8) !usize {
    try self.consume(.IDENTIFIER, errorMessage);
    try self.declareVariable();
    if (self.scope.depth > 0) return 0;
    return try self.identifierConstant();
}

fn markInitialized(self: *Compiler) void {
    self.scope.locals[self.scope.localCount - 1].initialized = true;
}

fn defineVariable(self: *Compiler, constantIndex: usize) !void {
    if (self.scope.depth > 0) {
        self.markInitialized();
        return;
    }
    try self.currentChunk().addDefineGlobal(constantIndex, self.previous.line);
}

fn identifierConstant(self: *Compiler) !usize {
    if (self.identifiers.get(self.previous.lexeme)) |constantIndex| {
        return constantIndex;
    } else {
        const object: *ByteCode.Object = try .initString(self.allocator, self.previous.lexeme);
        const constantIndex = try self.currentChunk().makeConstant(.{ .object = object });
        try self.identifiers.put(self.allocator, self.previous.lexeme, constantIndex);
        return constantIndex;
    }
}

fn addLocal(self: *Compiler) !void {
    if (self.scope.localCount == std.math.maxInt(u8)) {
        try self.errorAt(&self.previous, "Too many local variables in function.");
    }
    var local = &self.scope.locals[self.scope.localCount];
    local.name = self.previous;
    local.depth = self.scope.depth;
    local.initialized = false;
    self.scope.localCount += 1;
}

fn declareVariable(self: *Compiler) !void {
    if (self.scope.depth == 0) {
        return;
    }
    if (self.scope.localCount > 0) {
        var localIndex = self.scope.localCount;
        while (localIndex > 0) {
            localIndex -= 1;
            const local = self.scope.locals[localIndex];
            if (local.depth < self.scope.depth) {
                break;
            }
            // identifiersEqual is not necessary std.mem.eql already checks slice length
            if (std.mem.eql(u8, self.previous.lexeme, local.name.lexeme)) {
                try self.errorAt(&self.previous, "Already a variable with this name in this scope.");
            }
        }
    }
    try self.addLocal();
}

fn resolveLocal(self: *Compiler) !?u8 {
    if (self.scope.localCount > 0) {
        var localIndex = self.scope.localCount;
        while (localIndex >= 0) {
            localIndex -= 1;
            const local = self.scope.locals[localIndex];
            if (std.mem.eql(u8, self.previous.lexeme, local.name.lexeme)) {
                if (!local.initialized) {
                    try self.errorAt(&self.previous, "Can't read local variable in its own initializer.");
                }
                return localIndex;
            }
        }
    }
    return null;
}
