/*
 * Copyright (C) 2014 Patrick Mours
 * SPDX-License-Identifier: BSD-3-Clause
 */

#pragma once

#include "effect_symbol_table.hpp"

namespace reshadefx
{
	/// <summary>
	/// A parser for the ReShade FX shader language.
	/// </summary>
	class parser : symbol_table
	{
	public:
		// Define constructor explicitly because lexer class is not included here
		parser();
		~parser();

		/// <summary>
		/// Parses the provided source code and generate code for it.
		/// </summary>
		/// <param name="source">Source code string to parse.</param>
		/// <param name="backend">Code generation implementation to use.</param>
		/// <returns><see langword="true"/> if parsing was successfull, <see langword="false"/> otherwise.</returns>
		bool parse(std::string source, class codegen *backend);

		/// <summary>
		/// Gets the list of error messages.
		/// </summary>
		const std::string &errors() const { return _errors; }

	private:
		void error(const location &location, unsigned int code, const std::string &message);
		void warning(const location &location, unsigned int code, const std::string &message);

		void backup();
		void restore();

		bool peek(char tok) const { return _token_next.id == static_cast<tokenid>(tok); }
		bool peek(tokenid tokid) const { return _token_next.id == tokid; }
		void consume();
		void consume_until(char tok) { return consume_until(static_cast<tokenid>(tok)); }
		void consume_until(tokenid tokid);
		bool accept(char tok) { return accept(static_cast<tokenid>(tok)); }
		bool accept(tokenid tokid);
		bool expect(char tok) { return expect(static_cast<tokenid>(tok)); }
		bool expect(tokenid tokid);

		bool accept_symbol(std::string &identifier, scoped_symbol &symbol);
		bool accept_type_class(type &type);
		bool accept_type_qualifiers(type &type);
		bool accept_unary_op();
		bool accept_postfix_op();
		bool peek_multary_op(unsigned int &precedence) const;
		bool accept_assignment_op();

		bool parse_top(bool &parse_success);
		bool parse_struct();
		bool parse_function(type type, std::string name, shader_type stype, int num_threads[3]);
		bool parse_variable(type type, std::string name, bool global = false);
		bool parse_technique();
		bool parse_technique_pass(pass &info);
		bool parse_type(type &type);
		bool parse_array_length(type &type);
		bool parse_expression(expression &expression);
		bool parse_expression_unary(expression &expression);
		bool parse_expression_multary(expression &expression, unsigned int precedence = 0);
		bool parse_expression_assignment(expression &expression);
		bool parse_annotations(std::vector<annotation> &annotations);
		bool parse_statement(bool scoped);
		bool parse_statement_block(bool scoped);

		std::string _errors;

		class lexer *_lexer = nullptr;
		class codegen *_codegen = nullptr;

		token _token;
		token _token_next;
		token _token_backup;

		std::vector<uint32_t> _loop_break_target_stack;
		std::vector<uint32_t> _loop_continue_target_stack;

		// PrismShade: statements and expressions are parsed by recursive descent,
		// so nesting depth is bounded to fail with an error instead of
		// overflowing the stack. An expression level costs several stack frames,
		// so expressions get the lower limit. Real effects stay far below both.
		static constexpr unsigned int max_statement_depth = 4096;
		static constexpr unsigned int max_expression_depth = 1024;
		unsigned int _statement_depth = 0;
		unsigned int _expression_depth = 0;
		bool check_nesting_depth(unsigned int depth, unsigned int limit);
		struct nesting_scope
		{
			explicit nesting_scope(unsigned int &depth) : depth(depth) { ++depth; }
			~nesting_scope() { --depth; }
			unsigned int &depth;
		};

		// PrismShade: every loop also counts its iterations and ends after
		// loop_iteration_cap of them in one invocation (ADR 0066). A loop
		// whose count depends on data, such as qUINT MXAO's Auto sample count near
		// the camera, could otherwise keep the GPU busy long enough to hang the game.
		static constexpr uint32_t loop_iteration_cap = 16384;
		uint32_t start_loop_guard(const location &loc);
		uint32_t emit_loop_guard(const location &loc, uint32_t counter, uint32_t condition_value);
		void emit_loop_guard_step(const location &loc, uint32_t counter);
	};
}
